import 'dart:collection';
import 'dart:async';

import 'package:aves/model/db/db.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/origins.dart';
import 'package:aves/model/filters/covered/stored_album.dart';
import 'package:aves/model/metadata/address.dart';
import 'package:aves/model/metadata/catalog.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/model/source/analysis_controller.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/model/source/events.dart';
import 'package:aves/model/source/media_store_source.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/services/media/media_fetch_service.dart';
import 'package:aves/services/media/media_store_service.dart';
import 'package:aves/theme/durations.dart';
import 'package:aves_model/aves_model.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../common.dart';
import '../fake/db.dart';
import '../fake/media_fetch_service.dart';
import '../fake/media_store_service.dart';
import '../fake/storage_service.dart';

void main() {
  late _FaultDb db;
  late _ControlledFetchService fetch;
  late _ControlledMediaStoreService mediaStore;
  setUpAll(() async {
    await setUpAllServices();
    await getIt.unregister<LocalMediaDb>();
    db = _FaultDb();
    getIt.registerSingleton<LocalMediaDb>(db);
    await getIt.unregister<MediaFetchService>();
    fetch = _ControlledFetchService();
    getIt.registerSingleton<MediaFetchService>(fetch);
    await getIt.unregister<MediaStoreService>();
    mediaStore = _ControlledMediaStoreService();
    getIt.registerSingleton<MediaStoreService>(mediaStore);
  });
  setUp(() async {
    await setUpServices();
    db.failInsert = false;
    db.insertCalls = 0;
    db.failUpdate = false;
    db.updates.clear();
    db.refreshed.clear();
    fetch.reads = fetch.decoderClears = 0;
    db.cachedMedia = {};
    db.removedIds.clear();
    db.duplicates = null;
    fetch.response = null;
    fetch.started = null;
    (mediaFetchService as FakeMediaFetchService).entries = {};
  });
  tearDownAll(tearDownAllServices);

  test('加载旧库时同一媒体只保留最早的有效索引，不影响回收站和无内容 ID 的记录', () async {
    final entries = {for (final id in [7, 3, 5, 1, 9, 11]) FakeMediaStoreService.newImage('/DCIM', 'a$id', id: id, contentId: 123)};
    entries.elementAt(3).trashed = true;
    entries.elementAt(4).contentId = null;
    entries.last.contentId = null;
    db.cachedMedia = entries;
    addTearDown(() => entries.forEach((e) => e.dispose()));
    final source = MediaStoreSource()..canAnalyze = false;
    await _initSource(source);
    expect(source.allEntries.map((e) => e.id).toSet(), {1, 3, 9, 11});
    expect(db.removedIds, {5, 7}, reason: '不能按共享 URI 移除保留项或回收站记录');
  });

  test('已预载的多余索引按 ID 清理，保留同 URI 的有效项和无关顶部缓存', () async {
    final keeper = FakeMediaStoreService.newImage('/DCIM', 'original', id: 2, contentId: 123);
    final duplicate = FakeMediaStoreService.newImage('/DCIM', 'duplicate', id: 3, contentId: 123);
    final other = FakeMediaStoreService.newImage('/Other', 'unrelated', id: 4);
    db.cachedMedia = {keeper, duplicate, other};
    addTearDown(() => db.cachedMedia.forEach((e) => e.dispose()));
    settings.topEntryIds = [2, 3, 4];
    final source = MediaStoreSource()..canAnalyze = false;
    addTearDown(source.dispose);
    await source.init(scope: {StoredAlbumFilter('/DCIM', null)}, loadTopEntriesFirst: true);
    await source.waitUntilReady();
    expect(source.allEntries.map((e) => e.id).toSet(), {2, 4});
    expect(db.removedIds, {3});
  });

  test('新入库的多份重复索引一次移除并释放临时对象，不移除首份或其他媒体', () async {
    final copies = [for (var i = 1; i <= 3; i++) FakeMediaStoreService.newImage('/DCIM', 'copy$i', contentId: 789)];
    final other = FakeMediaStoreService.newImage('/DCIM', 'other', contentId: 998);
    mediaStore.entries = {...copies, other};
    final rows = <AvesEntry>{};
    db.duplicates = (entries) => rows..addAll(copies.skip(1).map((entry) => entry.copyWith()));
    final source = MediaStoreSource();
    await _initSource(source);
    expect(source.allEntries, {copies.first, other});
    expect(db.removedIds, copies.skip(1).map((entry) => entry.id).toSet());
    expect([...copies.skip(1), ...rows].every((entry) => entry.isDisposed), isTrue);
    expect(source.allEntries.any((entry) => entry.isDisposed), isFalse);
  });

  for (final allowed in [true, false]) {
    test('跨过十万项阈值不能改写用户的错误上报选择 $allowed', () async {
      settings.isErrorReportingAllowed = allowed;
      db.cachedMedia = {for (var i = 1; i <= 100001; i++) FakeMediaStoreService.newImage('/DCIM', 'image$i', id: i)};
      addTearDown(() => db.cachedMedia.forEach((e) => e.dispose()));
      final source = MediaStoreSource()..canAnalyze = false;
      await _initSource(source);
      expect(source.allEntries, hasLength(100001));
      await settings.reload();
      expect(settings.isErrorReportingAllowed, allowed);
    });
  }

  testWidgets('增量查询失败后从原基线补回媒体，再推进基线', (tester) async {
    const volume = 'external_primary';
    mediaStore.generation = {volume: 10};
    final source = _RetryProbeSource()..fail = false;
    await _initSource(source);
    const uri = 'content://media/external_primary/images/media/42';

    mediaStore.generation = {volume: 12};
    mediaStore.queryChanges = (_) async => throw PlatformException(code: 'query-failed');
    await source.checkForChanges();
    await tester.pump(ADurations.mediaContentChangeDebounceDelay);
    expect(source.calls, isEmpty, reason: '失败的查询不能当作一次成功同步');

    mediaStore.generation = {volume: 14};
    mediaStore.queryChanges = (baseline) async => (baseline[volume] ?? 0) < 11 ? [uri] : [];
    await source.checkForChanges();
    await tester.pump(ADurations.mediaContentChangeDebounceDelay);
    expect(source.calls, [
      {uri},
    ], reason: '没有新的媒体通知时也必须补回失败窗口内的文件');

    await source.checkForChanges();
    expect(mediaStore.changeBaselines, [
      {volume: 10},
      {volume: 10},
      {volume: 14},
    ]);
  });

  test('指定分析条目按图库顺序去重，读取 ID 列表次数与图库规模无关', () async {
    final ids = _CountIds([for (var id = 20000; id > 19000; id--) id, 1, 1, 30000]);
    db.cachedMedia = {for (var i = 1; i <= 20000; i++) FakeMediaStoreService.newImage('/DCIM', 'a$i', id: i)};
    final source = _AnalysisSelectionSource();
    addTearDown(source.dispose);
    final controller = AnalysisController(entryIds: ids, canStartService: false);
    addTearDown(controller.dispose);
    await source.init(scope: CollectionSource.fullScope, analysisController: controller);
    expect(await source.selected.future, [1, for (var id = 19001; id <= 20000; id++) id]);
    expect(ids.reads, lessThanOrEqualTo(ids.length + 1));
  });

  test('数据库临时写入失败后仍可再次刷新，无需重启图库', () async {
    final source = _LookupProbeSource();
    await _initSource(source);
    final entry = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'new');
    (mediaFetchService as FakeMediaFetchService).entries = {entry};

    db.failInsert = true;
    await expectLater(source.refreshUris({entry.uri}), throwsStateError);
    expect(source.isReady, isTrue, reason: '瞬时数据库故障不能锁死所有后续媒体变更');
    expect(entry.isDisposed, isTrue, reason: '写入失败的临时媒体对象也必须释放');

    db.failInsert = false;
    (mediaFetchService as FakeMediaFetchService).entries = {entry.copyWith()};
    expect(await source.refreshUris({entry.uri}), isEmpty);
    expect(source.allEntries.single.uri, entry.uri);
    expect(source.isReady, isTrue);
  });

  test('ID 核对失败不会清掉现有条目，空批次不访问媒体库', () async {
    final entry = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'keep');
    mediaStore.entries = {entry};
    final source = _LookupProbeSource();
    await _initSource(source);
    var queries = 0;
    mediaStore.checkIds = (ids) async {
      queries++;
      expect(ids, [entry.contentId]);
      throw PlatformException(code: 'partial-query-failed');
    };

    await source.refreshUris({'content://media/'});
    expect(queries, 0);
    await expectLater(source.refreshUris({entry.uri}), throwsA(isA<PlatformException>()));
    expect(source.allEntries, {entry}, reason: '查询失败与 ID 确认不存在是两种结果');
    expect(db.removedIds, isEmpty);
    expect(source.isReady, isTrue);

    mediaStore.checkIds = (ids) async => ids;
    await source.refreshUris({entry.uri});
    expect(source.allEntries, isEmpty);
    expect(db.removedIds, {entry.id});
  });

  test('冷启动先提供顶部缓存，并在限定相册内刷新修改时间不变的媒体', () async {
    const album = '${FakeStorageService.primaryPath}Pictures/test';
    final old = FakeMediaStoreService.newImage(album, 'before');
    final moved = old.copyWith(path: '$album/after.jpg');
    final missing = FakeMediaStoreService.newImage(album, 'removed');
    final other = FakeMediaStoreService.newImage('$album/Other', 'outside');
    db.cachedMedia = {old, missing, other};
    settings.topEntryIds = [old.id];
    final checking = Completer<Map<int, String?>>();
    final reconcile = Completer<({List<int> moved, List<int> removed})>();
    mediaStore.checkPaths = (paths, scoped) {
      expect(scoped, isTrue, reason: '单相册核对只应查询已知的媒体 ID');
      checking.complete(paths);
      return reconcile.future;
    };
    mediaStore.loadEntries = (known, directory) {
      expect(directory, album, reason: '进入单一相册不能触发完整图库加载');
      expect(known[moved.contentId], isNull, reason: '路径已变的文件不能靠修改时间跳过');
      return Stream.value(moved);
    };
    final source = _LookupProbeSource();
    addTearDown(source.dispose);

    final scope = {StoredAlbumFilter(album, null)};
    await source.init(scope: scope, loadTopEntriesFirst: true);
    expect(await checking.future, {old.contentId: old.path, missing.contentId: missing.path});
    expect(source.visibleEntries.single.path, old.path);
    expect(source.isReady, isFalse, reason: '顶部缓存可用于首屏，但不能提前标记全流程就绪');

    reconcile.complete((moved: [moved.contentId!], removed: [missing.contentId!]));
    await source.waitUntilReady();
    expect(source.allEntries, {moved});
    expect(moved.id, old.id, reason: '路径变更应保留条目身份和已有索引关系');
    expect(moved.dateModifiedMillis, old.dateModifiedMillis);
    expect(db.refreshed, {old.id}, reason: '冷启动替换索引也必须使旧指纹和派生信息失效');
    expect(fetch.decoderClears, 1);
    expect(source.loadedScope, scope);
    expect(db.removedIds, {missing.id});
  });

  test('批量变更只读取固定次数的全库快照，避免每个 URI 都遍历全库', () async {
    final entries = List.generate(30, (i) => FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'image$i'));
    (mediaStoreService as FakeMediaStoreService).entries = entries.toSet();
    final source = _LookupProbeSource();
    await _initSource(source);
    (mediaFetchService as FakeMediaFetchService).entries = entries.map((entry) => entry.copyWith()).toSet();
    source.snapshotReads = 0;

    expect(await source.refreshUris(entries.map((entry) => entry.uri).toSet()), isEmpty);
    expect(source.snapshotReads, lessThanOrEqualTo(2), reason: '成本应随图库和变更数相加增长，而不是相乘');
    expect(source.allEntries.length, entries.length);
  });

  test('数据源释放后不再接收设置事件', () async {
    final source = _LookupProbeSource();
    settings.basicLocale = const Locale('fr');
    await Future<void>.delayed(Duration.zero);
    expect(source.localeCallbacks, 1);
    source.dispose();

    settings.basicLocale = const Locale('en');
    await Future<void>.delayed(Duration.zero);
    expect(source.localeCallbacks, 1, reason: '已释放的数据源不能被全局设置流继续持有');
  });

  test('媒体查询尚未返回时退出，不会向已释放的数据源加入文件', () async {
    final source = _LookupProbeSource();
    await _initSource(source);
    final entry = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'pending');
    fetch.response = Completer<AvesEntry?>();
    fetch.started = Completer<void>();
    final additions = <EntryAddedEvent>[];
    final subscription = source.eventBus.on<EntryAddedEvent>().listen(additions.add);
    addTearDown(subscription.cancel);

    final refresh = source.refreshUris({entry.uri});
    await fetch.started!.future;
    source.dispose();
    fetch.response!.complete(entry);

    expect(await refresh, isEmpty);
    await Future<void>.delayed(Duration.zero);
    expect(source.allEntries, isEmpty);
    expect(additions, isEmpty, reason: '已退出的图库不能收到查询结果写回');
    expect(db.insertCalls, 0);
    expect(entry.isDisposed, isTrue);
  });

  test('初始媒体流尚未结束时退出，会取消订阅并释放未接管条目', () async {
    final source = _LookupProbeSource();
    final listened = Completer<void>();
    final controller = StreamController<AvesEntry>(onListen: listened.complete);
    mediaStore.entryStream = controller;
    final entry = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'initial-pending');

    await source.init(scope: CollectionSource.fullScope);
    await listened.future;
    controller.add(entry);
    await Future<void>.delayed(Duration.zero);
    source.dispose();
    await controller.close();
    await Future<void>.delayed(Duration.zero);

    expect(entry.isDisposed, isTrue);
    expect(source.allEntries, isEmpty);
    expect(db.insertCalls, 0, reason: '退出后的初始媒体流不能继续写入数据库');
  });

  test('初始媒体流结束但分析仍在途时退出，不会提前销毁条目', () async {
    final source = _DelayedInitialSource();
    final listened = Completer<void>();
    final controller = StreamController<AvesEntry>(onListen: listened.complete);
    mediaStore.entryStream = controller;
    final entry = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'initial-analysis');

    await source.init(scope: CollectionSource.fullScope);
    await listened.future;
    controller.add(entry);
    await controller.close();
    await source.analysisStarted.future;
    source.dispose();
    expect(entry.isDisposed, isFalse);

    source.releaseAnalysis.complete();
    await Future<void>.delayed(Duration.zero);
    expect(entry.isDisposed, isTrue);
  });

  test('同一媒体外部改名后保留用户记录，读写失败也不能提前清空原数据', () async {
    const album = '${FakeStorageService.primaryPath}Pictures/test';
    final source = MediaStoreSource();
    await _initSource(source);
    final entry = FakeMediaStoreService.newImage(album, 'original');
    source.addEntries({entry}, notify: false);
    final uri = entry.uri;
    expect(await source.refreshUris({uri}), {uri}, reason: '暂时读不到的媒体要重试而非删除');
    expect(source.getEntryById(entry.id), same(entry));
    db.failUpdate = true;
    fetch.entries = {entry.copyWith(path: '$album/renamed.jpg')};
    await expectLater(source.refreshUris({uri}), throwsStateError);
    expect(entry.path, '$album/original.jpg', reason: '写回失败不能让下次比对误认为已完成刷新');
    db.failUpdate = false;
    fetch.reads = 0;
    fetch.entries = {entry.copyWith(path: '$album/renamed.jpg')};
    expect(await source.refreshUris({uri}), isEmpty);
    expect(fetch.reads, 1);
    expect(entry.path, '$album/renamed.jpg');
    expect(db.updates.single, isNot(contains(EntryDataType.references)));
    expect(db.removedIds, isEmpty);
  });

  test('保留时间戳的编辑仍刷新大小、宽高和文件类型，未变化时不重复编目', () async {
    final source = MediaStoreSource();
    await _initSource(source);
    final entry = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures', 'edit');
    source.addEntries({entry}, notify: false);
    for (final change in [
      (AvesEntry e) => e.copyWith()..sizeBytes = 123456,
      (AvesEntry e) => e.copyWith(width: 500, height: 700),
      (AvesEntry e) => e.copyWith(sourceMimeType: 'image/png'),
    ]) {
      final incoming = change(entry);
      fetch.entries = {incoming};
      expect(await source.refreshUris({entry.uri}), isEmpty);
      expect(incoming.isDisposed, isTrue);
    }
    fetch.entries = {entry.copyWith()};
    expect(await source.refreshUris({entry.uri}), isEmpty);
    expect((entry.sizeBytes, entry.width, entry.height, entry.sourceMimeType), (123456, 500, 700, 'image/png'));
    expect(db.updates, hasLength(3));
    expect(fetch.decoderClears, 3);
  });

  test('重复 contentId 仍刷新原先的首个条目，索引优化不改变选择语义', () async {
    final first = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'first', contentId: 7);
    final second = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'second', contentId: 7);
    (mediaStoreService as FakeMediaStoreService).entries = {first, second};
    final source = _SelectionProbeSource();
    await _initSource(source);
    fetch.entries = {first.copyWith(path: '${FakeStorageService.primaryPath}Pictures/test/changed.jpg')};

    await source.refreshUris({first.uri});
    expect(source.refreshed, {first});
  });

  test('分析尚未结束时释放，立即解绑全局事件且不再发布状态', () async {
    final source = _DelayedAnalysisSource();
    await _initSource(source);
    final entry = FakeMediaStoreService.newImage('${FakeStorageService.primaryPath}Pictures/test', 'analyzing');
    fetch.entries = {entry};
    source.releaseAnalysis = Completer<void>();
    final states = <SourceState>[];
    final progress = <ProgressEvent>[];
    source.stateNotifier.addListener(() => states.add(source.state));
    source.progressNotifier.addListener(() => progress.add(source.progressNotifier.value));
    final refresh = source.refreshUris({entry.uri});
    await source.analysisStarted.future;
    source.dispose();
    final statesBeforeRelease = List.of(states);
    final localeCallbacks = source.localeCallbacks;

    settings.basicLocale = const Locale('ja');
    await Future<void>.delayed(Duration.zero);
    expect(source.localeCallbacks, localeCallbacks, reason: '全局订阅必须立即解绑，不能等待外部异步任务返回');
    expect(entry.isDisposed, isFalse, reason: '正在使用的媒体对象应在分析退出后再销毁');
    source.releaseAnalysis!.complete();
    await refresh;

    expect(states, statesBeforeRelease, reason: '退出后到达的异步回调不能发布 ready 状态');
    expect(progress, isEmpty);
    expect(entry.isDisposed, isTrue);
    expect(source.allEntries, isEmpty);
  });

  testWidgets('失败队列有限重试并保留 URI，下一次媒体事件可以恢复', (tester) async {
    final source = _RetryProbeSource();
    addTearDown(source.dispose);
    source.onStoreChanged('content://media/first');
    for (var i = 0; i < 4; i++) {
      await tester.pump(ADurations.mediaContentChangeDebounceDelay);
    }
    expect(source.calls, hasLength(4));
    await tester.pump(const Duration(seconds: 20));
    expect(source.calls, hasLength(4), reason: '持续故障不能产生无限后台重试');

    source.fail = false;
    source.onStoreChanged('content://media/second');
    await tester.pump(ADurations.mediaContentChangeDebounceDelay);
    expect(source.calls.last, {'content://media/first', 'content://media/second'}, reason: '失败批次不能因为队列清空而丢失');
    await tester.pump(const Duration(seconds: 20));
    expect(source.calls, hasLength(5));
  });

  testWidgets('释放数据源会取消尚未执行的变更刷新', (tester) async {
    final source = _RetryProbeSource();
    source.onStoreChanged('content://media/first');
    source.dispose();
    await tester.pump(const Duration(seconds: 20));
    expect(source.calls, isEmpty, reason: '已退出的图库或小组件不能被定时器继续刷新');
  });

  testWidgets('加载结束或恢复监控后会继续处理被暂缓的变更', (tester) async {
    final source = _RetryProbeSource()..fail = false;
    addTearDown(source.dispose);
    source.state = SourceState.loading;
    source.defer = true;
    source.onStoreChanged('content://media/first');
    for (var i = 0; i < 4; i++) {
      await tester.pump(ADurations.mediaContentChangeDebounceDelay);
    }
    source.defer = false;
    source.state = SourceState.ready;
    await tester.pump(ADurations.mediaContentChangeDebounceDelay);
    expect(source.calls, hasLength(5), reason: '长时间初始加载不能让期间的媒体变更永久滞留');

    source.defer = true;
    source.pauseMonitoring();
    source.onStoreChanged('content://media/second');
    for (var i = 0; i < 4; i++) {
      await tester.pump(ADurations.mediaContentChangeDebounceDelay);
    }
    source.defer = false;
    source.resumeMonitoring();
    await tester.pump(ADurations.mediaContentChangeDebounceDelay);
    expect(source.calls, hasLength(10));
    expect(source.calls.last, {'content://media/second'});
  });
}

Future<void> _initSource(MediaStoreSource source) async {
  addTearDown(source.dispose);
  final ready = Completer<void>();
  source.stateNotifier.addListener(() {
    if (source.isReady && !ready.isCompleted) ready.complete();
  });
  await source.init(scope: CollectionSource.fullScope);
  await ready.future;
}

class _FaultDb extends FakeAvesDb {
  bool failInsert = false, failUpdate = false;
  final updates = <Set<EntryDataType>>[];

  @override
  Future<void> updateEntry(int id, AvesEntry entry, {Set<EntryDataType> invalidate = const {}, bool clearTrash = false}) async {
    if (failUpdate) throw StateError('cannot save');
    updates.add(invalidate);
  }

  final refreshed = <int>{};
  int insertCalls = 0;
  Set<AvesEntry> cachedMedia = {};
  final removedIds = <int>{};
  Set<AvesEntry> Function(Set<AvesEntry>)? duplicates;

  @override
  Future<Set<AvesEntry>> searchLiveDuplicates(int origin, Set<AvesEntry>? entries) async => duplicates?.call(entries!) ?? {};

  @override
  Future<Set<AvesEntry>> loadEntries({int? origin, String? directory}) async => {
    if (origin == EntryOrigins.mediaStoreContent)
      for (final entry in cachedMedia)
        if (directory == null || entry.directory == directory) entry.copyWith(),
  };

  @override
  Future<Set<AvesEntry>> loadEntriesById(Set<int> ids) async => {for (final entry in cachedMedia.where((entry) => ids.contains(entry.id))) entry.copyWith()};

  @override
  Future<Set<CatalogMetadata>> loadCatalogMetadataById(Set<int> ids) async => {};

  @override
  Future<Set<AddressDetails>> loadAddressesById(Set<int> ids) async => {};

  @override
  Future<void> removeIds(Set<int> ids, {Set<EntryDataType>? dataTypes}) async {
    if (dataTypes == null || dataTypes.contains(EntryDataType.references)) removedIds.addAll(ids);
  }

  @override
  Future<void> insertEntries(Set<AvesEntry> entries, {Set<int> refreshedIds = const {}}) async {
    insertCalls++;
    refreshed.addAll(refreshedIds);
    if (failInsert) throw StateError('database write failed');
  }
}

class _ControlledFetchService extends FakeMediaFetchService {
  int reads = 0, decoderClears = 0;

  @override
  Future<void> clearDecoders() async => decoderClears++;

  Completer<AvesEntry?>? response;
  Completer<void>? started;

  @override
  Future<AvesEntry?> getEntry(String uri, String? mimeType, {bool allowUnsized = false}) async {
    reads++;
    final pending = response;
    if (pending != null) {
      if (started != null && !started!.isCompleted) started!.complete();
      return await pending.future;
    }
    return super.getEntry(uri, mimeType, allowUnsized: allowUnsized);
  }
}

class _ControlledMediaStoreService extends FakeMediaStoreService {
  StreamController<AvesEntry>? entryStream;
  Map<String, int>? generation;
  Future<List<String>> Function(Map<String, int?>)? queryChanges;
  Future<List<int>> Function(List<int>)? checkIds;
  Future<({List<int> moved, List<int> removed})> Function(Map<int, String?>, bool)? checkPaths;
  Stream<AvesEntry> Function(Map<int?, int?>, String?)? loadEntries;
  final changeBaselines = <Map<String, int?>>[];

  @override
  void reset() {
    super.reset();
    entryStream = null;
    generation = null;
    queryChanges = null;
    checkIds = null;
    checkPaths = null;
    loadEntries = null;
    changeBaselines.clear();
  }

  @override
  Future<Map<String, int>?> getGenerationByVolume() async => generation ?? await super.getGenerationByVolume();

  @override
  Future<List<String>> getChangedUris(Map<String, int?> sinceGenerationByVolume) async {
    changeBaselines.add(sinceGenerationByVolume);
    return await queryChanges?.call(sinceGenerationByVolume) ?? [];
  }

  @override
  Future<List<int>> checkObsoleteContentIds(List<int> knownContentIds) => checkIds?.call(knownContentIds) ?? super.checkObsoleteContentIds(knownContentIds);

  @override
  Future<({List<int> moved, List<int> removed})> checkKnownEntries(Map<int, String?> knownPathById, {bool scoped = false}) => checkPaths?.call(knownPathById, scoped) ?? super.checkKnownEntries(knownPathById, scoped: scoped);

  @override
  Stream<AvesEntry> getEntries(Map<int?, int?> knownEntries, {String? directory, Map<int, int?> knownSizes = const {}}) => loadEntries?.call(knownEntries, directory) ?? entryStream?.stream ?? super.getEntries(knownEntries, directory: directory);
}

class _SelectionProbeSource extends MediaStoreSource {
  Set<AvesEntry>? refreshed;

  @override
  Future<void> refreshEntries(Set<AvesEntry> entries, Set<EntryDataType> dataTypes, {Map<AvesEntry, AvesEntry> snapshots = const {}}) async {
    refreshed = entries;
  }
}

class _DelayedInitialSource extends _LookupProbeSource {
  final analysisStarted = Completer<void>();
  final releaseAnalysis = Completer<void>();

  @override
  Future<void> analyze(AnalysisController? analysisController, {Set<AvesEntry>? entries}) async {
    analysisStarted.complete();
    await releaseAnalysis.future;
  }
}

class _DelayedAnalysisSource extends _LookupProbeSource {
  final analysisStarted = Completer<void>();
  Completer<void>? releaseAnalysis;

  @override
  Future<void> analyze(AnalysisController? analysisController, {Set<AvesEntry>? entries}) async {
    final pending = releaseAnalysis;
    if (pending == null) return super.analyze(analysisController, entries: entries);
    analysisStarted.complete();
    await pending.future;
    state = SourceState.ready;
    setProgress(done: 1, total: 1);
  }
}

class _LookupProbeSource extends MediaStoreSource {
  int snapshotReads = 0, localeCallbacks = 0;

  @override
  Set<AvesEntry> get allEntries {
    snapshotReads++;
    return super.allEntries;
  }

  @override
  void invalidateStoredAlbumDisplayNames() {
    localeCallbacks++;
    super.invalidateStoredAlbumDisplayNames();
  }
}

class _RetryProbeSource extends MediaStoreSource {
  final List<Set<String>> calls = [];
  bool fail = true, defer = false;

  @override
  Future<Set<String>> refreshUris(Set<String> changedUris, {AnalysisController? analysisController}) async {
    calls.add(Set.of(changedUris));
    if (fail) throw StateError('temporary failure');
    if (defer) return changedUris;
    return {};
  }
}

class _CountIds extends ListBase<int> {
  final List<int> ids;
  int reads = 0;
  new(this.ids);
  @override
  int get length => ids.length;
  @override
  set length(int n) => throw UnsupportedError('read only');
  @override
  int operator [](int i) {
    reads++;
    return ids[i];
  }

  @override
  void operator []=(int i, int value) => throw UnsupportedError('read only');
}

class _AnalysisSelectionSource extends MediaStoreSource {
  final selected = Completer<List<int>>();
  @override
  Future<void> analyze(AnalysisController? controller, {Set<AvesEntry>? entries}) async {
    selected.complete(entries!.map((e) => e.id).toList());
  }
}
