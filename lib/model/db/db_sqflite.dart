import 'dart:io';

import 'package:aves/model/covers.dart';
import 'package:aves/model/db/db.dart';
import 'package:aves/model/db/db_sqflite_schema.dart';
import 'package:aves/model/db/db_sqflite_upgrade.dart';
import 'package:aves/model/dynamic_albums.dart';
import 'package:aves/model/duplicates/similar_fingerprint.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/origins.dart';
import 'package:aves/model/favourites.dart';
import 'package:aves/model/filters/filters.dart';
import 'package:aves/model/metadata/address.dart';
import 'package:aves/model/metadata/catalog.dart';
import 'package:aves/model/metadata/trash.dart';
import 'package:aves/model/vaults/details.dart';
import 'package:aves/model/viewer/video_playback.dart';
import 'package:aves/services/common/services.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

class SqfliteLocalMediaDb implements LocalMediaDb {
  late Database _db;

  @override
  Future<String> get path async => pContext.join(await getDatabasesPath(), 'metadata.db');

  static const entryTable = SqfliteLocalMediaDbSchema.entryTable;
  static const dateTakenTable = SqfliteLocalMediaDbSchema.dateTakenTable;
  static const metadataTable = SqfliteLocalMediaDbSchema.metadataTable;
  static const addressTable = SqfliteLocalMediaDbSchema.addressTable;
  static const favouriteTable = SqfliteLocalMediaDbSchema.favouriteTable;
  static const coverTable = SqfliteLocalMediaDbSchema.coverTable;
  static const dynamicAlbumTable = SqfliteLocalMediaDbSchema.dynamicAlbumTable;
  static const vaultTable = SqfliteLocalMediaDbSchema.vaultTable;
  static const trashTable = SqfliteLocalMediaDbSchema.trashTable;
  static const videoPlaybackTable = SqfliteLocalMediaDbSchema.videoPlaybackTable;
  static const similarFingerprintTable = SqfliteLocalMediaDbSchema.similarFingerprintTable;
  static const debugTable = SqfliteLocalMediaDbSchema.debugTable;

  static const _entryInsertSliceMaxCount = 10000; // number of entries
  static const _queryCursorBufferSize = 1000; // number of rows
  static const _idQuerySize = 900;
  static String _placeholders(int count) => List.filled(count, '?').join(',');
  bool _hasSearchIndex = false;
  static int _lastId = 0;

  @override
  int get nextId => ++_lastId;

  @override
  Future<void> init() async {
    _db = await openDatabase(
      await path,
      onCreate: (db, version) => SqfliteLocalMediaDbSchema.createLatestVersion(db),
      onUpgrade: LocalMediaDbUpgrader.upgradeDb,
      // A restored database can have the current schema version but lack this lookup index.
      onOpen: SqfliteLocalMediaDbSchema.createLiveDuplicatesIndex,
      version: 20,
    );

    _hasSearchIndex = (await _db.rawQuery("SELECT 1 FROM sqlite_master WHERE name = 'entrySearch' AND type = 'table'")).isNotEmpty;
    final maxIdRows = await _db.rawQuery('SELECT MAX(id) AS maxId FROM $entryTable');
    _lastId = (maxIdRows.firstOrNull?['maxId'] as int?) ?? 0;
  }

  @override
  Future<int> dbFileSize() async {
    final file = File(await path);
    return await file.exists() ? await file.length() : 0;
  }

  @override
  Future<void> reset() async {
    debugPrint('$runtimeType reset');
    await _db.close();
    await deleteDatabase(await path);
    await init();
  }

  @override
  Future<void> removeIds(Set<int> ids, {Set<EntryDataType>? dataTypes}) async {
    if (ids.isEmpty) return;

    final _dataTypes = dataTypes ?? EntryDataType.values.toSet();

    // using array in `whereArgs` and using it with `where arg IN ?` is a pain, so we prefer `batch` instead
    final batch = _db.batch();
    const where = 'id = ?';
    const coverWhere = 'entryId = ?';
    ids.forEach((id) {
      final whereArgs = [id];
      if (_dataTypes.contains(EntryDataType.basic)) batch.delete(entryTable, where: where, whereArgs: whereArgs);
      _batchInvalidateDerived(batch, id, _dataTypes);
      if (_dataTypes.contains(EntryDataType.references)) {
        batch.delete(favouriteTable, where: where, whereArgs: whereArgs);
        batch.delete(coverTable, where: coverWhere, whereArgs: whereArgs);
        batch.delete(trashTable, where: where, whereArgs: whereArgs);
        batch.delete(videoPlaybackTable, where: where, whereArgs: whereArgs);
      }
    });
    await batch.commit(noResult: true);
  }

  // debug

  @override
  Future<void> clearDebugLog() async {
    final count = await _db.delete(debugTable, where: '1');
    debugPrint('$runtimeType clearDebugLog deleted $count rows');
  }

  @override
  Future<List<String>> loadAllDebugLog() async {
    final rows = await _db.query(debugTable);
    return rows.map((row) => row['message'] as String).toList();
  }

  @override
  Future<void> addDebugLog(String message) async {
    await _db.insert(debugTable, {'message': message});
  }

  // similar media fingerprints

  @override
  Future<Set<SimilarFingerprint>> loadSimilarFingerprints(Set<int> ids) => _getByIds(ids, similarFingerprintTable, SimilarFingerprint.fromDatabaseMap);

  @override
  Future<void> saveSimilarFingerprints(Set<SimilarFingerprint> fingerprints) async {
    if (fingerprints.isEmpty) return;

    final batch = _db.batch();
    for (final fingerprint in fingerprints) {
      batch.insert(
        similarFingerprintTable,
        fingerprint.toDatabaseMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  @override
  Future<void> clearSimilarFingerprints() async {
    await _db.delete(similarFingerprintTable, where: '1');
  }

  // entries

  @override
  Future<void> clearEntries() async {
    final count = await _db.delete(entryTable, where: '1');
    await _db.delete(similarFingerprintTable, where: '1');
    debugPrint('$runtimeType clearEntries deleted $count rows');
  }

  @override
  Future<Set<AvesEntry>> loadEntries({int? origin, String? directory}) async {
    String? where;
    final whereArgs = <Object?>[];

    if (origin != null) {
      where = 'origin = ?';
      whereArgs.add(origin);
    }

    final entries = <AvesEntry>{};
    if (directory != null) {
      final parent = pContext.normalize(directory);
      final separator = pContext.separator;
      final prefix = parent.endsWith(separator) ? parent : '$parent$separator';
      final escapedPrefix = prefix.replaceAll('!', '!!').replaceAll('%', '!%').replaceAll('_', '!_');
      where = "${where != null ? '$where AND ' : ''}path LIKE ? ESCAPE '!'";
      whereArgs.add('$escapedPrefix%');
      final cursor = await _db.queryCursor(entryTable, where: where, whereArgs: whereArgs, bufferSize: _queryCursorBufferSize);

      while (await cursor.moveNext()) {
        final row = cursor.current;
        // skip entries in subfolders
        final path = row['path'] as String?;
        if (path != null && pContext.dirname(path) == parent) {
          entries.add(AvesEntry.fromMap(row));
        }
      }
    } else {
      final cursor = await _db.queryCursor(entryTable, where: where, whereArgs: whereArgs, bufferSize: _queryCursorBufferSize);
      while (await cursor.moveNext()) {
        entries.add(AvesEntry.fromMap(cursor.current));
      }
    }

    return entries;
  }

  @override
  Future<Set<AvesEntry>> loadEntriesById(Set<int> ids) => _getByIds(ids, entryTable, AvesEntry.fromMap);

  @override
  Future<void> insertEntries(Set<AvesEntry> entries, {Set<int> refreshedIds = const {}}) async {
    if (entries.isEmpty) return;
    final stopwatch = Stopwatch()..start();
    // slice entries to avoid memory issues
    int inserted = 0;
    await Future.forEach(entries.slices(_entryInsertSliceMaxCount), (slice) async {
      debugPrint('$runtimeType saveEntries inserting slice of [${inserted + 1}, ${inserted + slice.length}] entries');
      final batch = _db.batch();
      for (final entry in slice) {
        _batchInsertEntry(batch, entry);
        if (refreshedIds.contains(entry.id)) _batchInvalidateDerived(batch, entry.id, const {.basic, .catalog, .address});
      }
      await batch.commit(noResult: true);
      inserted += slice.length;
    });
    debugPrint('$runtimeType saveEntries complete in ${stopwatch.elapsed.inMilliseconds}ms for ${entries.length} entries');
  }

  @override
  Future<void> updateEntry(int id, AvesEntry entry, {Set<EntryDataType> invalidate = const {}, bool clearTrash = false}) async {
    final batch = _db.batch();
    batch.delete(entryTable, where: 'id = ?', whereArgs: [id]);
    _batchInsertEntry(batch, entry);
    _batchInvalidateDerived(batch, id, invalidate);
    if (clearTrash) batch.delete(trashTable, where: 'id = ?', whereArgs: [id]);
    await batch.commit(noResult: true);
  }

  // Refreshing an existing ID must never clear favourites, covers or playback progress.
  void _batchInvalidateDerived(Batch batch, int id, Set<EntryDataType> invalidate) {
    if (invalidate.contains(EntryDataType.basic)) batch.delete(similarFingerprintTable, where: 'id = ?', whereArgs: [id]);
    if (invalidate.contains(EntryDataType.catalog)) {
      batch.delete(dateTakenTable, where: 'id = ?', whereArgs: [id]);
      batch.delete(metadataTable, where: 'id = ?', whereArgs: [id]);
    }
    if (invalidate.contains(EntryDataType.address)) batch.delete(addressTable, where: 'id = ?', whereArgs: [id]);
  }

  void _batchInsertEntry(Batch batch, AvesEntry entry) {
    batch.insert(
      entryTable,
      entry.toDatabaseMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    // A move or recovery must commit the retention date with the file URI.
    if (entry.trashed) {
      final details = entry.trashDetails;
      if (details == null || details.id != entry.id) throw StateError('Missing bin details for entry ${entry.id}');
      _batchInsertTrashDetails(batch, details);
    }
  }

  @override
  Future<Set<AvesEntry>> searchLiveEntries(String query, {int? limit, int offset = 0}) async {
    if (_hasSearchIndex && RegExp(r'[^%_]{3}').hasMatch(query)) {
      final pattern = '%$query%';
      final rows = await _db.rawQuery(
        'SELECT * FROM $entryTable WHERE trashed = 0 AND origin = ? AND id IN ('
        'SELECT rowid FROM entrySearch WHERE title LIKE ? UNION SELECT rowid FROM entrySearch WHERE path LIKE ?) '
        'ORDER BY sourceDateTakenMillis DESC, id ASC LIMIT ? OFFSET ?',
        [EntryOrigins.mediaStoreContent, pattern, pattern, limit ?? -1, offset],
      );
      return rows.map(AvesEntry.fromMap).toSet();
    }
    final rows = await _db.query(
      entryTable,
      where: '(title LIKE ? OR path LIKE ?) AND trashed = 0 AND origin = ?',
      whereArgs: ['%$query%', '%$query%', EntryOrigins.mediaStoreContent],
      orderBy: 'sourceDateTakenMillis DESC, id ASC',
      limit: limit ?? -1,
      offset: offset,
    );
    return rows.map(AvesEntry.fromMap).toSet();
  }

  @override
  Future<Set<AvesEntry>> searchLiveDuplicates(int origin, Set<AvesEntry>? entries) async {
    final duplicates = <AvesEntry>{};
    final ids = entries?.map((entry) => entry.contentId).nonNulls.toSet();
    final Iterable<List<int>?> chunks = ids == null ? const [null] : ids.slices(_idQuerySize);
    for (final slice in chunks) {
      final filter = slice == null ? '' : ' AND contentId IN (${_placeholders(slice.length)})';
      final rows = await _db.rawQuery(
        // Preserve the oldest live ID and its existing metadata, including for groups larger than two.
        'SELECT e.* FROM $entryTable e WHERE e.origin = ? AND e.trashed = ?$filter '
        'AND EXISTS (SELECT 1 FROM $entryTable older WHERE older.contentId = e.contentId '
        'AND older.origin = e.origin AND older.trashed = 0 AND older.id < e.id)',
        [origin, 0, ...?slice],
      );
      duplicates.addAll(rows.map(AvesEntry.fromMap));
    }
    if (duplicates.isNotEmpty) {
      debugPrint('$runtimeType found ${duplicates.length} duplicate entries');
    }
    return duplicates;
  }

  // date taken

  @override
  Future<void> clearDates() async {
    final count = await _db.delete(dateTakenTable, where: '1');
    debugPrint('$runtimeType clearDates deleted $count rows');
  }

  @override
  Future<void> clearDatesWithoutTimeZone() async {
    final count = await _db.delete(dateTakenTable, where: 'timeZoneOffsetMinutes IS NULL');
    debugPrint('$runtimeType clearDatesWithoutTimeZone deleted $count rows');
  }

  @override
  Future<Map<int, DateAndZone>> loadDates() async {
    final result = <int, DateAndZone>{};
    final cursor = await _db.queryCursor(dateTakenTable, bufferSize: _queryCursorBufferSize);
    while (await cursor.moveNext()) {
      final row = cursor.current;
      final id = row['id'] as int;
      final dateMillis = row['dateMillis'] as int?;
      final timeZoneOffsetMinutes = row['timeZoneOffsetMinutes'] as int?;
      if (dateMillis != null) {
        result[id] = (dateMillis, timeZoneOffsetMinutes);
      }
    }
    return result;
  }

  // catalog metadata

  @override
  Future<void> clearCatalogMetadata() async {
    final count = await _db.delete(metadataTable, where: '1');
    debugPrint('$runtimeType clearCatalogMetadata deleted $count rows');
  }

  @override
  Future<void> clearCatalogMetadataWithoutTimeZone() async {
    final count = await _db.delete(metadataTable, where: 'timeZoneOffsetMinutes IS NULL');
    debugPrint('$runtimeType clearCatalogMetadataWithoutTimeZone deleted $count rows');
  }

  @override
  Future<Set<CatalogMetadata>> loadCatalogMetadata() async {
    final result = <CatalogMetadata>{};
    final cursor = await _db.queryCursor(metadataTable, bufferSize: _queryCursorBufferSize);
    while (await cursor.moveNext()) {
      result.add(CatalogMetadata.fromMap(cursor.current));
    }
    return result;
  }

  @override
  Future<Set<CatalogMetadata>> loadCatalogMetadataById(Set<int> ids) => _getByIds(ids, metadataTable, CatalogMetadata.fromMap);

  @override
  Future<void> saveCatalogMetadata(Set<CatalogMetadata> metadataEntries) async {
    if (metadataEntries.isEmpty) return;
    final stopwatch = Stopwatch()..start();
    try {
      final batch = _db.batch();
      metadataEntries.forEach((metadata) => _batchInsertMetadata(batch, metadata));
      await batch.commit(noResult: true);
      debugPrint('$runtimeType saveCatalogMetadata complete in ${stopwatch.elapsed.inMilliseconds}ms for ${metadataEntries.length} entries');
    } catch (error, stack) {
      debugPrint('$runtimeType failed to save metadata with error=$error\n$stack');
    }
  }

  @override
  Future<void> updateCatalogMetadata(int id, CatalogMetadata? metadata) async {
    final batch = _db.batch();
    batch.delete(dateTakenTable, where: 'id = ?', whereArgs: [id]);
    batch.delete(metadataTable, where: 'id = ?', whereArgs: [id]);
    _batchInsertMetadata(batch, metadata);
    await batch.commit(noResult: true);
  }

  void _batchInsertMetadata(Batch batch, CatalogMetadata? metadata) {
    if (metadata == null) return;
    final dateMillis = metadata.dateMillis ?? 0;
    if (dateMillis != 0) {
      batch.insert(
        dateTakenTable,
        {
          'id': metadata.id,
          'dateMillis': dateMillis,
          'timeZoneOffsetMinutes': metadata.timeZoneOffsetMinutes,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    batch.insert(
      metadataTable,
      metadata.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // address

  @override
  Future<void> clearAddresses() async {
    final count = await _db.delete(addressTable, where: '1');
    debugPrint('$runtimeType clearAddresses deleted $count rows');
  }

  @override
  Future<Set<AddressDetails>> loadAddresses() async {
    final result = <AddressDetails>{};
    final cursor = await _db.queryCursor(addressTable, bufferSize: _queryCursorBufferSize);
    while (await cursor.moveNext()) {
      result.add(AddressDetails.fromMap(cursor.current));
    }
    return result;
  }

  @override
  Future<Set<AddressDetails>> loadAddressesById(Set<int> ids) => _getByIds(ids, addressTable, AddressDetails.fromMap);

  @override
  Future<void> saveAddresses(Set<AddressDetails> addresses) async {
    if (addresses.isEmpty) return;
    final stopwatch = Stopwatch()..start();
    final batch = _db.batch();
    addresses.forEach((address) => _batchInsertAddress(batch, address));
    await batch.commit(noResult: true);
    debugPrint('$runtimeType saveAddresses complete in ${stopwatch.elapsed.inMilliseconds}ms for ${addresses.length} entries');
  }

  @override
  Future<void> updateAddress(int id, AddressDetails? address) async {
    final batch = _db.batch();
    batch.delete(addressTable, where: 'id = ?', whereArgs: [id]);
    _batchInsertAddress(batch, address);
    await batch.commit(noResult: true);
  }

  void _batchInsertAddress(Batch batch, AddressDetails? address) {
    if (address == null) return;
    batch.insert(
      addressTable,
      address.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // vaults

  @override
  Future<void> clearVaults() async {
    final count = await _db.delete(vaultTable, where: '1');
    debugPrint('$runtimeType clearVaults deleted $count rows');
  }

  @override
  Future<Set<VaultDetails>> loadAllVaults() async {
    final result = <VaultDetails>{};
    final cursor = await _db.queryCursor(vaultTable, bufferSize: _queryCursorBufferSize);
    while (await cursor.moveNext()) {
      result.add(VaultDetails.fromMap(cursor.current));
    }
    return result;
  }

  @override
  Future<void> addVaults(Set<VaultDetails> rows) async {
    if (rows.isEmpty) return;
    final batch = _db.batch();
    rows.forEach((row) => _batchInsertVault(batch, row));
    await batch.commit(noResult: true);
  }

  @override
  Future<void> updateVault(String oldName, VaultDetails row) async {
    final batch = _db.batch();
    batch.delete(vaultTable, where: 'name = ?', whereArgs: [oldName]);
    _batchInsertVault(batch, row);
    await batch.commit(noResult: true);
  }

  void _batchInsertVault(Batch batch, VaultDetails row) {
    batch.insert(
      vaultTable,
      row.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<void> removeVaults(Set<VaultDetails> rows) async {
    if (rows.isEmpty) return;

    // using array in `whereArgs` and using it with `where arg IN ?` is a pain, so we prefer `batch` instead
    final batch = _db.batch();
    rows.map((v) => v.name).forEach((name) => batch.delete(vaultTable, where: 'name = ?', whereArgs: [name]));
    await batch.commit(noResult: true);
  }

  // trash

  @override
  Future<void> clearTrashDetails() async {
    final count = await _db.delete(trashTable, where: '1');
    debugPrint('$runtimeType clearTrashDetails deleted $count rows');
  }

  @override
  Future<Set<TrashDetails>> loadAllTrashDetails() async {
    final result = <TrashDetails>{};
    final cursor = await _db.queryCursor(trashTable, bufferSize: _queryCursorBufferSize);
    while (await cursor.moveNext()) {
      // Incomplete legacy rows must be rediscovered, not treated as already tracked.
      final row = cursor.current;
      if (row case {'path': String path, 'dateMillis': int date} when path.isNotEmpty && date > 0) {
        result.add(TrashDetails.fromMap(row));
      }
    }
    return result;
  }

  @override
  Future<void> updateTrash(int id, TrashDetails? details) async {
    final batch = _db.batch();
    batch.delete(trashTable, where: 'id = ?', whereArgs: [id]);
    _batchInsertTrashDetails(batch, details);
    await batch.commit(noResult: true);
  }

  void _batchInsertTrashDetails(Batch batch, TrashDetails? details) {
    if (details == null) return;
    batch.insert(
      trashTable,
      details.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // favourites

  @override
  Future<void> clearFavourites() async {
    final count = await _db.delete(favouriteTable, where: '1');
    debugPrint('$runtimeType clearFavourites deleted $count rows');
  }

  @override
  Future<Set<FavouriteRow>> loadAllFavourites() async {
    final result = <FavouriteRow>{};
    final cursor = await _db.queryCursor(favouriteTable, bufferSize: _queryCursorBufferSize);
    while (await cursor.moveNext()) {
      result.add(FavouriteRow.fromMap(cursor.current));
    }
    return result;
  }

  @override
  Future<void> addFavourites(Set<FavouriteRow> rows) async {
    if (rows.isEmpty) return;
    final batch = _db.batch();
    rows.forEach((row) => _batchInsertFavourite(batch, row));
    await batch.commit(noResult: true);
  }

  @override
  Future<void> updateFavouriteId(int id, FavouriteRow row) async {
    final batch = _db.batch();
    batch.delete(favouriteTable, where: 'id = ?', whereArgs: [id]);
    _batchInsertFavourite(batch, row);
    await batch.commit(noResult: true);
  }

  void _batchInsertFavourite(Batch batch, FavouriteRow row) {
    batch.insert(
      favouriteTable,
      row.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<void> removeFavourites(Set<FavouriteRow> rows) async {
    if (rows.isEmpty) return;
    final ids = rows.map((row) => row.entryId);
    if (ids.isEmpty) return;

    // using array in `whereArgs` and using it with `where arg IN ?` is a pain, so we prefer `batch` instead
    final batch = _db.batch();
    ids.forEach((id) => batch.delete(favouriteTable, where: 'id = ?', whereArgs: [id]));
    await batch.commit(noResult: true);
  }

  // covers

  @override
  Future<void> clearCovers() async {
    final count = await _db.delete(coverTable, where: '1');
    debugPrint('$runtimeType clearCovers deleted $count rows');
  }

  @override
  Future<Set<CoverRow>> loadAllCovers() async {
    final result = <CoverRow>{};
    final cursor = await _db.queryCursor(coverTable, bufferSize: _queryCursorBufferSize);
    while (await cursor.moveNext()) {
      final rowMap = cursor.current;
      final row = CoverRow.fromMap(rowMap);
      if (row != null) {
        result.add(row);
      } else {
        debugPrint('$runtimeType failed to deserialize cover from row=$rowMap');
      }
    }
    return result;
  }

  @override
  Future<void> addCovers(Set<CoverRow> rows) async {
    if (rows.isEmpty) return;

    final batch = _db.batch();
    rows.forEach((row) => _batchInsertCover(batch, row));
    await batch.commit(noResult: true);
  }

  @override
  Future<void> updateCoverEntryId(int id, CoverRow row) async {
    final batch = _db.batch();
    batch.delete(coverTable, where: 'entryId = ?', whereArgs: [id]);
    _batchInsertCover(batch, row);
    await batch.commit(noResult: true);
  }

  void _batchInsertCover(Batch batch, CoverRow row) {
    batch.insert(
      coverTable,
      row.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<void> removeCovers(Set<CollectionFilter> filters) async {
    if (filters.isEmpty) return;

    // for backward compatibility, remove stored JSON instead of removing de/reserialized filters
    final obsoleteFilterJson = <String>{};

    final rows = await _db.query(coverTable);
    rows.forEach((row) {
      final filterJson = row['filter'] as String?;
      if (filterJson != null) {
        final filter = CollectionFilter.fromJson(filterJson);
        if (filters.any((v) => filter == v)) {
          obsoleteFilterJson.add(filterJson);
        }
      }
    });

    // using array in `whereArgs` and using it with `where arg IN ?` is a pain, so we prefer `batch` instead
    final batch = _db.batch();
    obsoleteFilterJson.forEach((filterJson) => batch.delete(coverTable, where: 'filter = ?', whereArgs: [filterJson]));
    await batch.commit(noResult: true);
  }

  // dynamic albums

  @override
  Future<int> clearDynamicAlbums() async {
    final count = await _db.delete(dynamicAlbumTable, where: '1');
    debugPrint('$runtimeType clearDynamicAlbums deleted $count rows');
    return count;
  }

  @override
  Future<Set<DynamicAlbumRow>> loadAllDynamicAlbums({int bufferSize = _queryCursorBufferSize}) async {
    final result = <DynamicAlbumRow>{};
    try {
      final cursor = await _db.queryCursor(dynamicAlbumTable, bufferSize: bufferSize);
      while (await cursor.moveNext()) {
        final rowMap = cursor.current;
        final row = DynamicAlbumRow.fromMap(rowMap);
        if (row != null) {
          result.add(row);
        } else {
          debugPrint('$runtimeType failed to deserialize dynamic album from row=$rowMap');
        }
      }
    } catch (error, stack) {
      debugPrint('$runtimeType failed to query table=$dynamicAlbumTable error=$error\n$stack');
      if (bufferSize > 1) {
        // a large row may prevent reading from the table because of cursor window size limit,
        // so we retry without buffer to read as many rows as we can, and removing the others
        debugPrint('$runtimeType retry to query table=$dynamicAlbumTable with no cursor buffer');
        final safeRows = await loadAllDynamicAlbums(bufferSize: 1);
        final clearedCount = await clearDynamicAlbums();
        await addDynamicAlbums(safeRows);
        final addedCount = safeRows.length;
        final lostCount = clearedCount - addedCount;
        debugPrint('$runtimeType kept $addedCount rows, lost $lostCount rows from table=$dynamicAlbumTable');
        return safeRows;
      }
    }
    return result;
  }

  @override
  Future<void> addDynamicAlbums(Set<DynamicAlbumRow> rows) async {
    if (rows.isEmpty) return;

    final batch = _db.batch();
    rows.forEach((row) => _batchInsertDynamicAlbum(batch, row));
    await batch.commit(noResult: true);
  }

  void _batchInsertDynamicAlbum(Batch batch, DynamicAlbumRow row) {
    batch.insert(
      dynamicAlbumTable,
      row.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<void> removeDynamicAlbums(Set<String> names) async {
    if (names.isEmpty) return;

    // using array in `whereArgs` and using it with `where arg IN ?` is a pain, so we prefer `batch` instead
    final batch = _db.batch();
    names.forEach((name) => batch.delete(dynamicAlbumTable, where: 'name = ?', whereArgs: [name]));
    await batch.commit(noResult: true);
  }

  // video playback

  @override
  Future<void> clearVideoPlayback() async {
    final count = await _db.delete(videoPlaybackTable, where: '1');
    debugPrint('$runtimeType clearVideoPlayback deleted $count rows');
  }

  @override
  Future<Set<VideoPlaybackRow>> loadAllVideoPlayback() async {
    final result = <VideoPlaybackRow>{};
    final cursor = await _db.queryCursor(videoPlaybackTable, bufferSize: _queryCursorBufferSize);
    while (await cursor.moveNext()) {
      final rowMap = cursor.current;
      final row = VideoPlaybackRow.fromMap(rowMap);
      if (row != null) {
        result.add(row);
      } else {
        debugPrint('$runtimeType failed to deserialize video playback from row=$rowMap');
      }
    }
    return result;
  }

  @override
  Future<VideoPlaybackRow?> loadVideoPlayback(int id) async {
    final rows = await _db.query(videoPlaybackTable, where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;

    return VideoPlaybackRow.fromMap(rows.first);
  }

  @override
  Future<void> addVideoPlayback(Set<VideoPlaybackRow> rows) async {
    if (rows.isEmpty) return;

    final batch = _db.batch();
    rows.forEach((row) => _batchInsertVideoPlayback(batch, row));
    await batch.commit(noResult: true);
  }

  void _batchInsertVideoPlayback(Batch batch, VideoPlaybackRow row) {
    batch.insert(
      videoPlaybackTable,
      row.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<void> removeVideoPlayback(Set<int> ids) async {
    if (ids.isEmpty) return;

    // using array in `whereArgs` and using it with `where arg IN ?` is a pain, so we prefer `batch` instead
    final batch = _db.batch();
    ids.forEach((id) => batch.delete(videoPlaybackTable, where: 'id = ?', whereArgs: [id]));
    await batch.commit(noResult: true);
  }

  // convenience methods

  Future<Set<T>> _getByIds<T>(Set<int> ids, String table, T Function(Map<String, Object?> row) mapRow) async {
    final result = <T>{};
    for (final slice in ids.slices(_idQuerySize)) {
      final rows = await _db.query(table, where: 'id IN (${_placeholders(slice.length)})', whereArgs: slice);
      result.addAll(rows.map(mapRow));
    }
    return result;
  }
}
