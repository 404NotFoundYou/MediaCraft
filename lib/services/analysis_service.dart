import 'dart:async';
import 'dart:ui';

import 'package:aves/l10n/l10n.dart';
import 'package:aves/model/device.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/model/source/analysis_controller.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/model/source/media_store_source.dart';
import 'package:aves/services/common/channel.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/utils/android_file_utils.dart';
import 'package:aves/view/view.dart';
import 'package:aves_model/aves_model.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:leak_tracker/leak_tracker.dart';
import 'package:permission_handler/permission_handler.dart';

class AnalysisService {
  static const _platform = AvesMethodChannel('deckers.thibault/aves/analysis');

  static Future<void> registerCallback() async {
    try {
      await _platform.invokeMethod('registerCallback', <String, Object?>{
        // callback needs to be annotated with `@pragma('vm:entry-point')` to work in release mode
        'callbackHandle': PluginUtilities.getCallbackHandle(_init)?.toRawHandle(),
      });
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
  }

  static Future<bool> startService({required bool force, List<int>? entryIds}) async {
    // from Android 13 (API 33), notifications are off by default,
    // so the user needs to grant the permission to see the service notification
    unawaited(Permission.notification.request());

    await reportService.log('Start analysis service${entryIds != null ? ' for ${entryIds.length} items' : ''}');
    try {
      await _platform.invokeMethod('startAnalysis', <String, Object?>{
        'entryIds': entryIds,
        'force': force,
      });
      return true;
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
      return false;
    }
  }
}

const _channel = AvesMethodChannel('deckers.thibault/aves/analysis_service_background');

@pragma('vm:entry-point')
Future<void> _init() async {
  WidgetsFlutterBinding.ensureInitialized();
  EquatableConfig.stringify = true;
  try {
    initPlatformServices();
    await androidFileUtils.init();
    await localMediaDb.init();
    await device.init();
    await mobileServices.init();
    await settings.init(monitorPlatformSettings: false, shouldSanitize: false);
    await reportService.init();
    videoMetadataFetcher.init();
  } catch (error) {
    await _channel.invokeMethod('stop', {'success': false});
    rethrow;
  }

  final analyzer = Analyzer();
  _channel.setMethodCallHandler((call) {
    switch (call.method) {
      case 'start':
        unawaited(analyzer.start(call.arguments));
        return Future.value(true);
      case 'stop':
        analyzer.stop();
        return Future.value(true);
      default:
        throw PlatformException(code: 'not-implemented', message: 'failed to handle method=${call.method}');
    }
  });
  try {
    await _channel.invokeMethod('initialized');
  } on PlatformException catch (e, stack) {
    await reportService.recordError(e, stack);
  }
}

class Analyzer with WidgetsBindingObserver {
  late AppLocalizations _l10n;
  AnalysisController? _controller;
  Timer? _notificationUpdateTimer;
  final _source = MediaStoreSource();

  SourceState get sourceState => _source.state;

  static const notificationUpdateInterval = Duration(seconds: 1);

  new() {
    debugPrint('$runtimeType create');
    if (kFlutterMemoryAllocationsEnabled) {
      LeakTracking.dispatchObjectCreated(
        library: 'aves',
        className: '$Analyzer',
        object: this,
      );
    }
    WidgetsBinding.instance.addObserver(this);
  }

  void dispose() {
    debugPrint('$runtimeType dispose');
    if (kFlutterMemoryAllocationsEnabled) {
      LeakTracking.dispatchObjectDisposed(object: this);
    }
    _notificationUpdateTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _source.dispose();
    _controller?.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();
    reportService.log('Analyzer memory pressure');
  }

  Future<void> start(Object? args) async {
    var success = false;
    try {
      final entryIds = args is Map ? (args['entryIds'] as List?)?.cast<int>() : null;
      await reportService.log('Analyzer start for ${entryIds?.length ?? 'all'} entries');
      final controller = _controller = AnalysisController(
        canStartService: false,
        entryIds: entryIds,
        force: args is Map && args['force'] == true,
      );
      settings.systemLocalesFallback = await deviceService.getLocales();
      _l10n = await AppLocalizations.delegate.load(settings.resolvedLocale);
      await _source.init(scope: CollectionSource.fullScope, analysisController: controller);
      _notificationUpdateTimer = Timer.periodic(notificationUpdateInterval, (_) => _updateNotification());
      await _source.waitUntilReady();
      success = !controller.isStopping;
    } catch (error, stack) {
      await reportService.recordError(error, stack);
    } finally {
      _notificationUpdateTimer?.cancel();
      await _channel.invokeMethod('stop', {'success': success});
    }
  }

  void stop() {
    _controller?.enableStopSignal();
    _notificationUpdateTimer?.cancel();
  }

  Future<void> _updateNotification() async {
    final title = sourceState.getName(_l10n);
    if (title == null) return;

    final progress = _source.progressNotifier.value;
    final progressive = progress.total != 0 && sourceState != SourceState.locatingCountries;

    try {
      await _channel.invokeMethod('updateNotification', <String, Object?>{
        'title': title,
        'message': progressive ? '${progress.done}/${progress.total}' : null,
      });
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
  }
}
