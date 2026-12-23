// Opt-in Android smoke test. Use a disposable Libre debug installation only.
// External files: moving.mp4 (12 s), audio-only.mp4, long.mp4 (24 s, changing scenes), short.mp4 (6..16 s cut).
// After READY, kill the worker process once checkpoint.db contains at least 32 rows, then relaunch.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aves/model/db/db_sqflite.dart';
import 'package:aves/model/db/db_sqflite_schema.dart';
import 'package:aves/model/duplicates/duplicate_models.dart';
import 'package:aves/model/duplicates/similar_fingerprint.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/origins.dart';
import 'package:aves/model/metadata/trash.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/services/device_service.dart';
import 'package:aves/services/duplicate_service.dart';
import 'package:aves/utils/android_file_utils.dart';
import 'package:aves/widgets/duplicates/duplicate_options.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqflite/sqflite.dart';

const _channel = MethodChannel('deckers.thibault/aves/duplicates');
void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

class _SmokeDb(final String location) extends SqfliteLocalMediaDb {
  @override
  Future<String> get path async => location;
}

Future<void> databaseProbe(Directory dir) async {
  final path = '${dir.path}/metadata.db';
  final old = await openDatabase(
    path,
    version: 19,
    onCreate: (db, _) async {
      for (final table in SqfliteLocalMediaDbSchema.allTables.where((t) => t != 'similarFingerprints')) {
        await SqfliteLocalMediaDbSchema.createTable(db, table);
      }
      await db.execute('CREATE TABLE similarFingerprints(id INTEGER PRIMARY KEY)');
      await db.execute('INSERT INTO similarFingerprints VALUES(1)');
      final batch = db.batch();
      for (var i = 1; i <= 20000; i++) {
        batch.insert('entry', {
          'id': i,
          'contentId': i % 19999,
          'origin': EntryOrigins.mediaStoreContent,
          'uri': 'content://smoke/$i',
          'path': '/DCIM/相册/$i.jpg',
          'title': i == 117 ? 'a-mid-NAME-b' : 'file$i',
          'sourceMimeType': 'image/jpeg',
          'sourceDateTakenMillis': i,
        });
      }
      batch.insert('favourites', {'id': 117});
      await batch.commit(noResult: true);
    },
  );
  await old.close();
  final media = _SmokeDb(path);
  await media.init();
  final db = await openDatabase(path);
  check((await media.loadAllFavourites()).single.entryId == 117, 'migration lost favourite');
  final ids = {for (var i = 1; i <= 20000; i++) i};
  final entries = await media.loadEntriesById(ids);
  check(entries.length == ids.length, 'batched ids missing');
  final indexes = await db.rawQuery('PRAGMA index_list(entry)');
  check(indexes.any((row) => row['name'] == 'entry_content_id_origin_trashed'), 'missing live media lookup index after upgrade');
  final duplicateWatch = Stopwatch()..start();
  check((await media.searchLiveDuplicates(EntryOrigins.mediaStoreContent, entries)).single.id == 20000, 'batched duplicate IDs');
  debugPrint('SCAN_QA DB 20000 rows batched duplicate lookup ${duplicateWatch.elapsedMilliseconds} ms');
  check((await media.searchLiveDuplicates(EntryOrigins.mediaStoreContent, {})).isEmpty, 'empty filter');
  // Keep the oldest live ID, even if a trashed or unrelated record shares its content ID.
  for (final id in [20001, 20002, 20003, 20004]) {
    await db.insert('entry', {'id': id, 'contentId': 1, 'origin': id == 20004 ? EntryOrigins.vault : EntryOrigins.mediaStoreContent, 'trashed': id == 20003 ? 1 : 0, 'uri': 'content://smoke/$id', 'sourceMimeType': 'image/jpeg'});
  }
  final duplicates = await media.searchLiveDuplicates(EntryOrigins.mediaStoreContent, entries);
  final redundant = duplicates.map((entry) => entry.id).toSet();
  check(redundant.length == 3 && redundant.containsAll({20000, 20001, 20002}), 'multi-row duplicate index');
  await media.removeIds(redundant);
  check((await media.searchLiveDuplicates(EntryOrigins.mediaStoreContent, null)).isEmpty, 'duplicate rows left after one pass');
  check((await media.loadEntriesById({1, 20003, 20004})).length == 3, 'lost keeper, trash or unrelated origin');
  debugPrint('SCAN_QA PASS duplicate index cleanup preserves keeper, trash and other origins');
  // Neither the indexed nor the short LIKE path may spend a suggestion slot on vault or bin files.
  await db.execute("UPDATE entry SET title='a-mid-NAME-b', sourceDateTakenMillis=99999 WHERE id IN (20003,20004)");
  for (final term in ['NA', 'id-Nam']) {
    check((await media.searchLiveEntries(term)).single.id == 117, 'private search result for $term');
  }
  final watch = Stopwatch()..start();
  for (var i = 0; i < 10; i++) {
    check((await media.searchLiveEntries('id-Nam', limit: 9)).single.id == 117, 'substring');
  }
  debugPrint('SCAN_QA DB 20000 rows 10 queries ${watch.elapsedMilliseconds} ms, SQLite ${await db.rawQuery('SELECT sqlite_version()')}, index ${await db.rawQuery("SELECT name FROM sqlite_master WHERE name='entrySearch'")}');
  await db.execute("UPDATE entry SET title='changed' WHERE id=117");
  check((await media.searchLiveEntries('id-Nam')).isEmpty, 'stale old search terms');
  await db.execute("INSERT OR REPLACE INTO entry(id,title,uri,origin,sourceMimeType) VALUES(117,'new-term','content://smoke/117',?,'image/jpeg')", [EntryOrigins.mediaStoreContent]);
  check((await media.searchLiveEntries('changed')).isEmpty && (await media.searchLiveEntries('w-ter')).single.id == 117, 'replacement');
  await db.execute('DELETE FROM entry WHERE id=117');
  check((await media.searchLiveEntries('w-ter')).isEmpty, 'deleted search terms');
  await db.close();
  await _checkRetentionAndRefresh(path);
}

Future<void> _checkRetentionAndRefresh(String path) async {
  final media = _SmokeDb(path);
  await media.init();
  var db = await openDatabase(path);
  const id = 118;
  final entry = (await media.loadEntriesById({id})).single;
  const trashPath = '/bin/118.jpg';
  final trashed = entry.copyWith(uri: Uri.file(trashPath).toString(), trashed: true)
    ..contentId = null
    ..trashDetails = TrashDetails(id: id, path: trashPath, dateMillis: DateTime.now().millisecondsSinceEpoch);
  for (final table in ['entry', 'trash']) {
    await db.execute("CREATE TRIGGER fail_move BEFORE INSERT ON $table WHEN NEW.id=$id BEGIN SELECT RAISE(ABORT,'interrupted move'); END");
    try {
      await media.updateEntry(id, trashed);
      throw StateError('interrupted move committed');
    } on DatabaseException catch (error) {
      check(error.toString().contains('interrupted move'), 'unexpected transaction failure: $error');
    }
    await db.close();
    await media.init();
    db = await openDatabase(path);
    await db.execute('DROP TRIGGER fail_move');
    check((await media.loadEntriesById({id})).single.uri == entry.uri && (await media.loadAllTrashDetails()).isEmpty, 'partial bin move survived restart');
  }
  await media.updateEntry(id, trashed);
  await db.close();
  await media.init();
  db = await openDatabase(path);
  check((await media.loadEntriesById({id})).single.trashed && (await media.loadAllTrashDetails()).single == trashed.trashDetails, 'lost bin date on restart');
  await media.updateEntry(id, entry, clearTrash: true);
  await db.insert('trash', {'id': 20003, 'path': '/bin/legacy.jpg', 'dateMillis': null});
  check((await media.loadAllTrashDetails()).isEmpty, 'restored or incomplete records must not supply a deletion date');
  await db.insert('favourites', {'id': id});
  await db.insert('covers', {'filter': 'album', 'entryId': id});
  await db.insert('videoPlayback', {'id': id, 'resumeTimeMillis': 137});
  await db.insert('metadata', {'id': id});
  await db.insert('address', {'id': id});
  final renamed = entry.copyWith(path: '/DCIM/renamed.jpg');
  await media.updateEntry(id, renamed, invalidate: EntryDataType.values.toSet());
  await db.close();
  await media.init();
  db = await openDatabase(path);
  check((await media.loadEntriesById({id})).single.path == renamed.path, 'new path not persisted');
  check((await db.query('favourites', where: 'id=$id')).isNotEmpty, 'refresh lost favourite');
  check((await db.query('covers')).single['entryId'] == id, 'refresh lost cover');
  check((await db.query('videoPlayback')).single['resumeTimeMillis'] == 137, 'refresh lost playback');
  check((await db.query('metadata')).isEmpty && (await db.query('address')).isEmpty, 'stale derived data');
  await db.close();
  debugPrint('SCAN_QA PASS atomic bin writes, recovery, search privacy and refreshed user references after reopen');
}

Future<Map> waitJob(String id) async {
  for (var i = 0; i < 400; i++) {
    final status = (await _channel.invokeMapMethod('scanStatus', {'id': id}))!;
    if (status.containsKey('groups')) return status;
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
  throw StateError('scan timed out');
}

Future<void> largeScanProbe() async {
  // Distinct sizes avoid file I/O and isolate candidate submission from media decoding.
  final entries = List.generate(
    50000,
    (i) => AvesEntry.fromMap({
      'id': 100000 + i,
      'uri': 'content://smoke/large/$i',
      'path': '/DCIM/Camera/image$i.jpg',
      'sourceMimeType': 'image/jpeg',
      'sizeBytes': i + 1,
      'origin': 1,
    }),
  );
  Future<void> scan() async {
    final event = await duplicateService.scan(entries, onlyNew: true).last as DuplicateScanCompleted;
    check(!event.result.cancelled && event.result.groups.isEmpty && event.result.issues.isEmpty, 'large scan lost its result');
  }

  try {
    await scan();
    final history = await duplicateService.history();
    check(history.first['parts'] == 196, 'large scan did not use bounded input batches');
    final data = Directory(await getDatabasesPath()).parent;
    final db = await openDatabase('${data.path}/no_backup/duplicate-scans/cache.db', singleInstance: false);
    try {
      final count = Sqflite.firstIntValue(await db.rawQuery("SELECT COUNT(*) FROM seen WHERE mode='scan' AND id>=100000"));
      check(count == entries.length, 'large scan lost candidates: $count');
      // Reject an attempted rewrite of an unchanged row, even if the final values would look correct.
      await db.execute("CREATE TRIGGER qa_seen BEFORE INSERT ON seen WHEN EXISTS(SELECT 1 FROM seen WHERE mode=NEW.mode AND id=NEW.id AND uri=NEW.uri) BEGIN SELECT RAISE(ABORT,'redundant seen write'); END");
      try {
        await scan();
        entries.last.uri = 'content://smoke/reused';
        await scan();
        check((await db.rawQuery('SELECT uri FROM seen WHERE mode=? AND id=?', ['scan', entries.last.id])).single['uri'] == entries.last.uri, 'changed URI not recorded');
      } finally {
        await db.execute('DROP TRIGGER qa_seen');
      }
    } finally {
      await db.close();
    }
    debugPrint('SCAN_QA PASS 50000 candidates in 196 parts, zero unchanged seen writes, changed URI saved');
  } finally {
    for (final entry in entries) {
      entry.dispose();
    }
  }
}

// Measure sampled highs, not a hard upper bound. RSS also includes Dart and native allocations.
Future<T> measure<T>(String stage, Future<T> Function() run) async {
  var heap = 0, rss = 0, samples = 0;
  Future<void> sample() async {
    final sizes = await deviceService.getHeapSizes({MemorySizeType.used, MemorySizeType.max});
    final used = sizes[MemorySizeType.used]!;
    final currentRss = ProcessInfo.currentRss;
    if (used > heap) heap = used;
    if (currentRss > rss) rss = currentRss;
    if (samples++ == 0) debugPrint('SCAN_QA START $stage maxHeap=${sizes[MemorySizeType.max]}');
  }

  await sample();
  final timer = Timer.periodic(const Duration(milliseconds: 100), (_) => unawaited(sample()));
  try {
    return await run();
  } finally {
    timer.cancel();
    await sample();
    debugPrint('SCAN_QA MEMORY $stage samples=$samples heap=$heap rss=$rss');
  }
}

Future<void> largeReportProbe(Directory dir) async {
  // Unknown sizes generate real input issues without requiring thousands of on-disk files.
  const count = 20000;
  final prefix = 'content://smoke/${'album/' * 220}';
  final entries = List.generate(count, (i) => AvesEntry.fromMap({'id': i + 1, 'uri': '$prefix$i', 'sourceMimeType': 'image/jpeg', 'origin': 1}));
  try {
    final scan = await measure('scan', () => duplicateService.scan(entries).last) as DuplicateScanCompleted;
    check(scan.result.issues.length == count && scan.result.groups.isEmpty, 'incomplete large report');
  } finally {
    for (final entry in entries) {
      entry.dispose();
    }
  }
  final id = (await duplicateService.history()).first['id'] as String;
  final root = Directory(await getDatabasesPath()).parent;
  final bytes = await File('${root.path}/no_backup/duplicate-scans/$id/result').length();
  check(bytes > 24 * 1024 * 1024, 'test report must exceed 1/8 of a 192 MiB heap');
  final restored = await measure('restore', () => duplicateService.watch(id).last) as DuplicateScanCompleted;
  final result = restored.result;
  check(result.issues.length == count && result.issues.map((issue) => issue.entryId).toSet().length == count, 'lost issues on reload');
  for (final format in ['csv', 'json']) {
    final file = File('${dir.path}/report.$format');
    final csv = format == 'csv';
    await measure(format, () => writeDuplicateReport(file, result, csv: csv));
    // These synthetic fields contain neither newlines nor braces. Count without reloading the whole file.
    final text = file.openRead().transform(utf8.decoder);
    final rows = csv ? await text.transform(const LineSplitter()).length - 1 : await text.map((s) => '{'.allMatches(s).length).reduce((a, b) => a + b) - 1;
    check(rows == count, 'lost $format rows: $rows');
    debugPrint('SCAN_QA PASS $format rows=$rows bytes=${await file.length()}');
  }
  debugPrint('SCAN_QA PASS large report bytes=$bytes');
}

Future<void> movedAlbumProbe(Directory dir) async {
  final album = await Directory('${dir.path}/album').create();
  final entries = <AvesEntry>[];
  try {
    for (var i = 0; i < 940; i++) {
      final file = await File('${album.path}/image-$i.jpg').writeAsBytes([1, 2, 3]);
      entries.add(
        AvesEntry.fromMap({
          'id': 20000 + i,
          'uri': file.uri.toString(),
          'path': file.path,
          'sourceMimeType': 'image/jpeg',
          'sizeBytes': 3,
          'dateModifiedMillis': file.lastModifiedSync().millisecondsSinceEpoch,
          'origin': EntryOrigins.mediaStoreContent,
        }),
      );
    }
    final first = await duplicateService.scan(entries).last as DuplicateScanCompleted;
    check(first.result.groups.single.members.length == entries.length && first.result.issues.isEmpty, 'missing duplicate copies');
    // Reuse the original metadata so every moved file hits the digest cache before byte verification.
    await album.rename('${dir.path}/moved');
    final second = await duplicateService.scan(entries).last as DuplicateScanCompleted;
    final result = second.result;
    check(result.groups.isEmpty && result.issues.length == entries.length && result.issues.map((i) => i.entryId).toSet().containsAll(entries.map((e) => e.id)), 'missing album must report each URI once');
    final id = (await duplicateService.history()).first['id'] as String;
    final restored = await duplicateService.watch(id).last as DuplicateScanCompleted;
    check(restored.result.issues.length == entries.length, 'lost missing album report on reopen');
    debugPrint('SCAN_QA PASS moved album, one issue per cached file and history reload');
  } finally {
    for (final entry in entries) {
      entry.dispose();
    }
  }
}

Future<void> probe() async {
  final dir = await Directory.systemTemp.createTemp('duplicate-qa-');
  final fixture = Directory('/storage/emulated/0/Android/data/com.mediacraft.app.libre.debug/files');
  final marker = File('${fixture.path}/qa-job');
  try {
    initPlatformServices();
    await androidFileUtils.init();
    await localMediaDb.init();
    if (await marker.exists()) {
      final id = (await marker.readAsString()).trim();
      check(((await _channel.invokeListMethod<Map>('scanHistory'))!).any((j) => j['id'] == id), 'lost task');
      final result = await waitJob(id);
      final saved = await localMediaDb.loadSimilarFingerprints({for (var i = 0; i < 80; i++) 100 + i});
      check(!result.containsKey('fingerprints') && (result['issues'] as List).isEmpty && (result['groups'] as List).isEmpty, 'resume lost result');
      check(saved.length == 80 && saved.every((fp) => fp.videoPHashes.length == 7 && fp.clipPHashes.isEmpty), 'resume lost fingerprints');
      debugPrint('SCAN_QA PASS restored worker after restart $id');
      return;
    }
    await databaseProbe(dir);
    await largeScanProbe();
    await movedAlbumProbe(dir);
    await largeReportProbe(dir);
    final moving = File('${fixture.path}/moving.mp4');
    final audio = File('${fixture.path}/audio-only.mp4');
    Map<String, Object?> member(int id, File file) => {
      'entryId': id,
      'uri': file.uri.toString(),
      'sizeBytes': file.lengthSync(),
      'dateModifiedMillis': file.lastModifiedSync().millisecondsSinceEpoch,
      'mimeType': 'video/mp4',
      'path': file.path,
      'isVideo': true,
      'width': 320,
      'height': 180,
    };
    final first = member(1, moving);
    final copied = await moving.copy('${dir.path}/copy.mp4');
    final second = member(2, copied);
    Future<String> enqueue(String mode, List<Map> members, {bool onlyNew = false}) async => (await _channel.invokeMethod<String>(mode, {'members': members, 'onlyNew': onlyNew}))!;
    final exact = await waitJob(await enqueue('scan', [first, second]));
    final group = (exact['groups'] as List).single as Map;
    final verify = (await _channel.invokeMapMethod('verifySelection', {
      'members': [first, second],
      'expectedSizeBytes': group['sizeBytes'],
      'expectedDigest': group['digest'],
    }))!;
    check(verify['valid'] == true, 'byte verification');
    final wide = [
      first,
      for (var i = 0; i < 905; i++) {...first, 'entryId': 1000 + i, 'uri': 'content://smoke/$i', 'sizeBytes': 1000000 + i},
      second,
    ];
    final filtered = await waitJob(await enqueue('scan', wide, onlyNew: true));
    check((filtered['groups'] as List).isEmpty && (filtered['issues'] as List).isEmpty, 'known group crossed query batches');
    final replaced = member(2, await moving.copy('${dir.path}/replaced.mp4'));
    check(((await waitJob(await enqueue('scan', [first, replaced], onlyNew: true)))['groups'] as List).length == 1, 'reused ID with a new URI was hidden');
    final similar = await waitJob(await enqueue('scanSimilar', [first, second, member(3, audio)]));
    check((similar['groups'] as List).isEmpty, 'exact duplicates presented as visual');
    check(((similar['issues'] as List).single as Map)['entryId'] == 3, 'audio-only missing from failures');
    check(!similar.containsKey('fingerprints'), 'history carried the fingerprint cache');
    final cached = await localMediaDb.loadSimilarFingerprints({1, 2});
    check(cached.length == 2 && cached.every((fp) => fp.videoPHashes.length == 7 && fp.clipPHashes.isEmpty), 'same-duration clip reads or incomplete cache');
    // A v0.6.12-format row is reusable even when reading its URI would fail.
    final missing = {...first, 'entryId': 7, 'uri': '${first['uri']}.missing', 'path': '${first['path']}.missing'};
    await localMediaDb.saveSimilarFingerprints({SimilarFingerprint.fromMap({...cached.first.toMap(), ...missing, 'durationMillis': cached.first.durationMillis})});
    check(((await waitJob(await enqueue('scanSimilar', [missing])))['issues'] as List).isEmpty, 'legacy cache not reused');
    final changed = {...missing, 'dateModifiedMillis': 1};
    check(((await waitJob(await enqueue('scanSimilar', [changed])))['issues'] as List).length == 1, 'stale cache reused');
    final clips = [member(8, File('${fixture.path}/long.mp4')), member(9, File('${fixture.path}/short.mp4'))];
    for (var run = 0; run < 2; run++) {
      final report = await waitJob(await enqueue('scanSimilar', clips));
      final match = (report['groups'] as List).single as Map;
      check(match['fragment'] == true && match['highConfidence'] == false, 'offset clip must be review only');
      final aligned = ((match['frames'] as Map).values.single as List).first as List;
      check(aligned.take(2).toSet().containsAll({0, 6000}), 'wrong clip alignment: $aligned');
      check(!report.containsKey('fingerprints'), 'clip result contains cache');
    }
    final preview = await _channel.invokeMethod<Uint8List>('samplePreview', {'member': first, 'timeMillis': 1000});
    check(preview != null && preview.length > 100, 'preview missing');
    debugPrint('SCAN_QA PASS byte verification, incremental, seven frames, contact sheet, audio-only');
    final members = [for (var i = 0; i < 80; i++) member(100 + i, await moving.copy('${fixture.path}/qa-copy-$i.mp4'))];
    final job = await enqueue('scanSimilar', members);
    await marker.writeAsString(job, flush: true);
    debugPrint('SCAN_QA READY restart $job');
  } finally {
    await dir.delete(recursive: true);
  }
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: Scaffold(body: Text('Android scan regression probe'))));
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    try {
      await probe();
    } catch (error, stack) {
      debugPrint('SCAN_QA FAIL $error\n$stack');
    }
  });
}
