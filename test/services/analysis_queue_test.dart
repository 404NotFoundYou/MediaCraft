import 'dart:async';

import 'package:aves/locale/aves_locale.dart';
import 'package:aves/model/availability.dart';
import 'package:aves/model/metadata/address.dart';
import 'package:aves/model/metadata/catalog.dart';
import 'package:aves/model/source/analysis_controller.dart';
import 'package:aves/model/source/media_store_source.dart';
import 'package:aves/services/common/service_policy.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/services/geocoding_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

import '../common.dart';
import '../fake/availability.dart';
import '../fake/media_store_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final geocoder = _Geocoder();
  setUpAll(() async {
    await setUpAllServices();
    await getIt.unregister<AvesAvailability>();
    getIt.registerSingleton<AvesAvailability>(_Availability());
    getIt.registerSingleton<GeocodingService>(geocoder);
  });
  setUp(() async {
    await setUpServices();
    scanServicePolicy.debugConcurrentTaskMaxOverride = 1;
    geocoder.calls = 0;
  });
  tearDown(() => scanServicePolicy.debugConcurrentTaskMaxOverride = null);
  tearDownAll(tearDownAllServices);

  test('重复提交同一个回调时每个调用者都能按顺序拿到自己的结果', () async {
    final gate = Completer<void>();
    final running = scanServicePolicy.call(() => gate.future);
    var calls = 0;
    Future<int> read() async => ++calls;
    final first = scanServicePolicy.call(read);
    final second = scanServicePolicy.call(read);
    gate.complete();
    await running;
    await second;
    expect(calls, 2, reason: '复用同一个函数不应覆盖先入队的请求');
    expect(await Future.wait([first, second]), [1, 2]);
  });

  test('其他任务占用队列时发出停止信号，只允许已经开始的分析完成', () async {
    scanServicePolicy.debugConcurrentTaskMaxOverride = 3;
    final controller = AnalysisController();
    addTearDown(controller.dispose);
    final gate = Completer<void>();
    final other = scanServicePolicy.call(() => gate.future);
    final started = <int>[];
    final finished = <int>[];
    final analysis = controller.processEntries([1, 2, 3, 4, 5], (id) async {
      started.add(id);
      await gate.future;
      finished.add(id);
    });
    expect(started, [1, 2]);
    controller.enableStopSignal();
    gate.complete();
    await Future.wait([other, analysis]);
    expect(finished, [1, 2], reason: '排队但还没开始的第三项不能触发新的读取');
  });

  for (final stage in ['编目', '国家识别', '地点解析']) {
    test('$stage 在第一项完成时停止，剩余任务不能继续读媒体或调用地理服务', () async {
      final source = MediaStoreSource();
      final controller = AnalysisController();
      final entries = {for (var i = 1; i <= 100; i++) FakeMediaStoreService.newImage('/DCIM', 'photo$i', id: i)};
      addTearDown(() {
        source.dispose();
        controller.dispose();
        for (final entry in entries) {
          entry.dispose();
        }
      });
      if (stage != '编目') {
        for (final entry in entries) {
          entry.catalogMetadata = CatalogMetadata(id: entry.id, latitude: 31 + entry.id / 100, longitude: 120);
          if (stage == '地点解析') entry.addressDetails = AddressDetails(id: entry.id, countryCode: 'CN', countryName: 'CHN');
        }
      }
      source.progressNotifier.addListener(() {
        if (source.progressNotifier.value.done == 1) controller.enableStopSignal();
      });
      var maxPending = 0;
      final sub = scanServicePolicy.queueStream.listen((state) {
        final pending = state.queueByPriority[ServiceCallPriority.normal] ?? 0;
        if (pending > maxPending) maxPending = pending;
      });
      addTearDown(sub.cancel);
      if (stage == '编目') {
        await source.catalogEntries(controller, entries);
      } else {
        await source.locateEntries(controller, entries);
      }
      expect(controller.isStopping, isTrue);
      expect(source.progressNotifier.value.done, 1);
      expect(geocoder.calls, stage == '地点解析' ? 1 : 0);
      expect(maxPending, lessThanOrEqualTo(1), reason: '并发限制也应约束提前排队的任务数');
    });
  }
}

class _Availability extends FakeAvesAvailability {
  @override
  Future<bool> get canLocatePlaces async => true;
}

class _Geocoder implements GeocodingService {
  int calls = 0;

  @override
  Future<List<Address>> getAddress(LatLng coordinates, AvesLocale locale) async {
    calls++;
    return [];
  }
}
