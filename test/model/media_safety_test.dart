import 'dart:io';

import 'package:aves/model/covers.dart';
import 'package:aves/model/db/db.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/extensions/props.dart';
import 'package:aves/model/entry/origins.dart';
import 'package:aves/model/favourites.dart';
import 'package:aves/model/filters/covered/stored_album.dart';
import 'package:aves/model/filters/covered/tag.dart';
import 'package:aves/model/filters/favourite.dart';
import 'package:aves/model/metadata/address.dart';
import 'package:aves/model/metadata/catalog.dart';
import 'package:aves/model/metadata/trash.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/model/source/media_store_source.dart';
import 'package:aves/services/common/image_op_events.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/services/global_search.dart';
import 'package:aves/services/media/media_edit_service.dart';
import 'package:aves_model/aves_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

import '../common.dart';
import '../fake/db.dart';
import '../fake/media_store_service.dart';
import '../fake/storage_service.dart';

class _Db extends FakeAvesDb {
  final entries = <AvesEntry>[];
  final metadata = <CatalogMetadata>{};
  final savedFavourites = <FavouriteRow>{};

  @override
  Future<Set<FavouriteRow>> loadAllFavourites() async => savedFavourites.toSet();

  @override
  Future<Set<AvesEntry>> loadEntries({int? origin, String? directory}) async => entries.where((e) => e.origin == origin).map((e) => e.copyWith()).toSet();

  @override
  Future<Set<AvesEntry>> searchLiveEntries(String query, {int? limit, int offset = 0}) async => entries.skip(offset).take(limit!).map((e) => e.copyWith()).toSet();

  @override
  Future<Set<CatalogMetadata>> loadCatalogMetadataById(Set<int> ids) async => metadata.where((row) => ids.contains(row.id)).toSet();

  @override
  Future<Set<AddressDetails>> loadAddressesById(Set<int> ids) async => {};
}

class _Edits extends Fake implements MediaEditService {
  final requested = <int>[];

  @override
  Stream<ImageOpEvent> delete({String? opId, required Iterable<AvesEntry> entries}) {
    requested.addAll(entries.map((e) => e.id));
    return const Stream.empty();
  }
}

class _Source extends MediaStoreSource {
  int snapshots = 0;

  @override
  Set<AvesEntry> get allEntries {
    snapshots++;
    return super.allEntries;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final db = _Db();
  final edits = _Edits();
  setUpAll(() async {
    await setUpAllServices();
    await initializeDateFormatting();
    await getIt.unregister<LocalMediaDb>();
    getIt.registerSingleton<LocalMediaDb>(db);
    getIt.registerSingleton<MediaEditService>(edits);
  });
  setUp(setUpServices);
  tearDown(() {
    edits.requested.clear();
    (storageService as FakeStorageService).untrackedTrashPaths.clear();
    for (final e in db.entries) {
      e.dispose();
    }
    db.entries.clear();
    db.metadata.clear();
    db.savedFavourites.clear();
  });
  tearDownAll(tearDownAllServices);
  const album = '/storage/emulated/0/DCIM';
  AvesEntry image(int id) => FakeMediaStoreService.newImage(album, 'image$id', id: id);

  test('回收站重启后只有可确认超过 30 天的项目能发出永久删除请求', () async {
    final now = DateTime.now();
    final times = [null, 0, -1, now.subtract(const Duration(days: 29)).millisecondsSinceEpoch, now.subtract(const Duration(days: 31)).millisecondsSinceEpoch, now.add(const Duration(days: 1)).millisecondsSinceEpoch];
    for (final (i, time) in times.indexed) {
      final path = '/bin/$i.jpg';
      db.entries.add(
        image(i)
          ..trashed = true
          ..contentId = null
          ..uri = Uri.file(path).toString()
          ..trashDetails = time == null ? null : TrashDetails(id: i, path: path, dateMillis: time),
      );
    }
    final source = MediaStoreSource();
    addTearDown(source.dispose);
    await source.init(scope: CollectionSource.fullScope);
    await source.waitUntilReady();
    expect(edits.requested, [4]);
    expect(source.getEntryById(0)!.trashDaysLeft, isNull);
  });

  test('找回多条中断记录只需要一次图库快照，补全回收站日期后保留原件', () async {
    final dir = await Directory.systemTemp.createTemp('mediacraft-recovery-');
    final files = <File>[];
    addTearDown(() async {
      for (final file in files) {
        await file.delete();
      }
      await dir.delete();
    });
    final source = _Source();
    addTearDown(source.dispose);
    await source.loadDates();
    for (var i = 0; i < 16; i++) {
      final file = await File(pContext.join(dir.path, '$i.jpg')).writeAsString('original');
      files.add(file);
      source.addEntries({
        image(i)
          ..uri = Uri.file(file.path).toString()
          ..trashed = true,
      }, notify: false);
    }
    (storageService as FakeStorageService).untrackedTrashPaths = files.map((f) => f.path).toSet();
    source.snapshots = 0;
    expect(await source.recoverUntrackedTrashItems(), isEmpty);
    expect(source.snapshots, 1);
    expect(source.allEntries.every((e) => e.trashDetails != null && !e.isExpiredTrash), isTrue);
    for (final file in files) {
      expect(await file.readAsString(), 'original');
    }
  });

  test('回收站没有普通目标路径，不能替换其他缺少路径的收藏', () async {
    final source = MediaStoreSource();
    addTearDown(source.dispose);
    await source.loadDates();
    final target = image(702);
    final other = image(703)..path = null;
    source.addEntries({target, other}, notify: false);
    await favourites.add({other});
    final filter = StoredAlbumFilter(album, null);
    await covers.set(filter: filter, entryId: other.id, packageName: null, color: null);
    await source.updateAfterMove(
      todoEntries: {target},
      moveType: .toBin,
      destinationAlbums: {},
      movedOps: {
        MoveOpEvent(uri: target.uri, success: true, skipped: false, deleted: false, newFields: const {'trashed': true, 'trashPath': '/bin/702.jpg'}),
      },
    );
    expect(target.trashed, isTrue);
    expect(source.getEntryById(other.id), same(other));
    expect(favourites.isFavourite(other), isTrue);
    expect(covers.of(filter)?.entryId, other.id);
  });

  test('普通移动只移除真实同路径的旧索引，不能波及无路径收藏', () async {
    final source = MediaStoreSource();
    addTearDown(source.dispose);
    await source.loadDates();
    final moved = image(704), replaced = image(705), unrelated = image(706)..path = null;
    source.addEntries({moved, replaced, unrelated}, notify: false);
    await favourites.add({replaced, unrelated});
    await source.updateAfterMove(
      todoEntries: {moved},
      moveType: .move,
      destinationAlbums: {album},
      movedOps: {
        MoveOpEvent(uri: moved.uri, success: true, skipped: false, deleted: false, newFields: {'path': replaced.path}),
      },
    );
    expect(source.getEntryById(replaced.id), isNull);
    expect(source.getEntryById(moved.id), same(moved));
    expect(favourites.isFavourite(replaced), isFalse);
    expect(favourites.isFavourite(unrelated), isTrue);
  });

  test('批量改名仍只更新同一 URI 首个条目', () async {
    final source = MediaStoreSource();
    addTearDown(source.dispose);
    await source.loadDates();
    final first = image(41), second = image(42)..uri = first.uri;
    source.addEntries({first, second}, notify: false);
    await source.updateAfterRename(
      todoEntries: {first, second},
      movedOps: {
        MoveOpEvent(uri: first.uri, success: true, skipped: false, deleted: false, newFields: const {'path': '$album/renamed.jpg'}),
      },
      persist: true,
    );
    expect(first.path, '$album/renamed.jpg');
    expect(second.path, '$album/image42.jpg');
  });

  test('系统建议使用已保存的标签和收藏进行隐私筛选，不读取真实媒体', () async {
    db.entries.addAll([image(1), image(2), image(3)]);
    db.metadata.add(CatalogMetadata(id: 1, xmpSubjects: 'private'));
    db.savedFavourites.add(const FavouriteRow(entryId: 2));
    settings.hiddenFilters = {TagFilter('private'), FavouriteFilter.instance};
    final results = await getGlobalSearchSuggestions({'query': 'image', 'use24hour': true});
    expect(results.single['data'], db.entries.last.uri);
  });

  test('系统建议翻过隐藏结果，隐私规则更改和无法解析时不得返回私密字段', () async {
    db.entries.addAll([
      for (var i = 0; i < 11; i++) image(i)..path = '/hidden/$i.jpg',
      image(12)..origin = EntryOrigins.vault,
      image(13)..trashed = true,
      image(15)..path = '/vault/private/private.jpg',
      image(16)..path = null,
      image(14),
    ]);
    const query = {'query': 'image', 'use24hour': true};
    settings.hiddenFilters = {StoredAlbumFilter('/hidden', null)};
    final results = await getGlobalSearchSuggestions(query);
    expect(results.single['data'], db.entries.last.uri);
    settings.hiddenFilters = {StoredAlbumFilter(album, null), StoredAlbumFilter('/hidden', null)};
    expect(await getGlobalSearchSuggestions(query), isEmpty);
    await settings.store.setStringList(SettingKeys.hiddenFiltersKey, ['{"type":"or","filters":[{"type":"unsupported"}]}']);
    expect(await getGlobalSearchSuggestions(query), isEmpty, reason: '不能静默忽略无法还原的子筛选条件');
    await settings.store.setStringList(SettingKeys.hiddenFiltersKey, ['invalid']);
    expect(await getGlobalSearchSuggestions(query), isEmpty);
  });
}
