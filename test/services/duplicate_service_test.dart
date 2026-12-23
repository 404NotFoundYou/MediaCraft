import 'dart:async';
import 'dart:collection';

import 'package:aves/model/duplicates/duplicate_models.dart';
import 'package:aves/services/duplicate_service.dart';
import 'package:aves/widgets/duplicates/duplicate_selection.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fake/media_store_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('deckers.thibault/aves/duplicates');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('跨页的相似组仍只有一个保留项，对照帧和失败项顺序不变', () async {
    final offsets = <int?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final offset = call.arguments['offset'] as int?;
      offsets.add(offset);
      final id = offset == null ? 1 : 2;
      return {
        'groups': [
          {
            'id': 'video',
            'sizeBytes': 5,
            'digest': 'video-1',
            'kind': 'video',
            'members': [
              {'entryId': id, 'uri': 'media/$id', 'sizeBytes': 5},
            ],
            'frames': {
              id: [
                [0, id * 100, true],
              ],
            },
          },
        ],
        'issues': [
          {'entryId': id + 2, 'uri': 'missing/$id', 'code': 'missing', 'message': '缺少文件'},
        ],
        if (offset == null) 'nextOffset': 1024,
      };
    });
    final event = await DuplicateService().watch('report').single as DuplicateScanCompleted;
    expect(offsets, [null, 1024]);
    final group = event.result.groups.single;
    expect(group.members.map((m) => m.entryId), [1, 2]);
    expect(group.frames[1]!.single.member, 100);
    expect(group.frames[2]!.single.member, 200);
    expect(event.result.issues.map((i) => i.entryId), [3, 4]);
    final selection = DuplicateSelection([group])..select('video', 2, true);
    expect(selection.selectedIds, {2});
    selection.keep('video', 2);
    expect(selection.selectedIds, isEmpty);
    expect(selection.keepers, {'video': 2});
  });

  test('后续分页损坏时不发布残缺分组，也不重复请求同一页', () async {
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      return {'groups': [], 'issues': [], 'nextOffset': 12};
    });
    await expectLater(DuplicateService().watch('report'), emitsError(isA<StateError>()));
    expect(calls, 2);
  });

  test('unknown media size is reported instead of silently skipped', () async {
    final entry = FakeMediaStoreService.newImage('DCIM', 'unknown-size')..sizeBytes = null;
    List<dynamic>? platformMembers;
    List<dynamic>? issues;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'scan') {
        platformMembers = (call.arguments as Map)['members'] as List;
        issues = (call.arguments as Map)['issues'] as List;
        return 'job';
      }
      expect(call.method, 'scanStatus');
      return <String, Object?>{
        'groups': <Object?>[],
        'issues': issues,
        'cancelled': false,
      };
    });

    final event = await DuplicateService().scan([entry]).single as DuplicateScanCompleted;

    expect(platformMembers, isEmpty);
    expect(event.result.groups, isEmpty);
    expect(event.result.issues.single.code, 'invalid-size');
    expect(event.result.issues.single.entryId, entry.id);
  });

  test('large scans bound each wire message, preserve the starting snapshot and publish only the final batch', () async {
    final entries = List.generate(50000, (i) => FakeMediaStoreService.newImage('/DCIM/Camera', 'image$i', id: i + 1));
    final originalUri = entries.last.uri;
    var received = 0, chunks = 0, largest = 0;
    messenger.setMockMessageHandler(channel.name, (message) async {
      final call = channel.codec.decodeMethodCall(message);
      if (call.method == 'scanStatus') {
        expect(received, entries.length);
        return channel.codec.encodeSuccessEnvelope({'groups': [], 'issues': []});
      }
      expect(call.method, 'scan');
      final args = call.arguments as Map;
      final members = args['members'] as List;
      expect(args['uploadId'], chunks == 0 ? null : 'job');
      expect(members.length, lessThanOrEqualTo(256));
      if (chunks++ == 0) entries.last.uri = 'changed-during-upload';
      if (message!.lengthInBytes > largest) largest = message.lengthInBytes;
      received += members.length;
      expect(args['more'], received < entries.length);
      if (received == entries.length) expect(members.last['uri'], originalUri);
      return channel.codec.encodeSuccessEnvelope('job');
    });
    await DuplicateService().scan(entries).single;
    expect(chunks, 196);
    expect(largest, lessThan(100 * 1024));
    for (final entry in entries) {
      entry.dispose();
    }
  });

  test('a failed continuation discards its private staging job and allows a new scan', () async {
    final entries = List.generate(257, (i) => FakeMediaStoreService.newImage('/DCIM', 'a$i'));
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'discardScanUpload') {
        expect(call.arguments['id'], 'staged');
        return null;
      }
      if (call.method == 'scanStatus') return {'groups': [], 'issues': []};
      if (call.arguments['uploadId'] != null) throw PlatformException(code: 'disk-full');
      return 'staged';
    });
    final service = DuplicateService();
    await expectLater(service.scan(entries), emitsError(isA<PlatformException>()));
    await service.scan([]).single;
    expect(calls, ['scan', 'scan', 'discardScanUpload', 'scan', 'scanStatus']);
    for (final entry in entries) {
      entry.dispose();
    }
  });

  for (final lastBatch in [false, true]) {
    test('cancel during ${lastBatch ? 'final' : 'first'} upload only affects this scan and permits an immediate restart', () async {
      final entries = List.generate(lastBatch ? 1 : 1025, (i) => FakeMediaStoreService.newImage('/DCIM', 'item$i', id: i + 1));
      final started = Completer<void>();
      final response = Completer<String>();
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'scan') {
          if (started.isCompleted) return 'next';
          started.complete();
          return response.future;
        }
        if (call.method == 'scanStatus') return {'groups': [], 'issues': [], 'cancelled': call.arguments['id'] == 'first'};
        expect(call.arguments['id'], 'first');
        return null;
      });
      final service = DuplicateService();
      final scan = service.scan(entries).single;
      await started.future;
      final cancellation = service.cancel();
      response.complete('first');
      await cancellation;
      expect(((await scan) as DuplicateScanCompleted).result.cancelled, isTrue);
      if (lastBatch) {
        expect(calls, unorderedEquals(['scan', 'cancel', 'scanStatus']));
      } else {
        expect(calls, ['scan', 'discardScanUpload'], reason: 'do not submit the four remaining batches');
      }
      expect(((await service.scan([]).single) as DuplicateScanCompleted).result.cancelled, isFalse);
      for (final entry in entries) {
        entry.dispose();
      }
    });
  }

  for (final similar in [false, true]) {
    test('${similar ? 'similar' : 'exact'} selection validates identity pairs in one pass without bypassing native verification', () async {
      final items = List.generate(4096, (i) => DuplicateMember(entryId: i, uri: 'content://test/$i', sizeBytes: 3, dateModifiedMillis: null));
      final members = _CountedMembers(items);
      final group = DuplicateGroup(id: 'group', sizeBytes: 3, digest: 'digest', kind: similar ? 'image' : 'exact', members: members);
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls++;
        expect(call.method, similar ? 'verifySimilarSelection' : 'verifySelection');
        expect(call.arguments['members'], hasLength(items.length));
        return {'valid': true, 'issues': []};
      });
      final service = DuplicateService();
      final verify = similar ? service.verifySimilarSelection : service.verifySelection;
      expect((await verify(group: group, keeper: items.first, deleteMembers: items.skip(1))).valid, isTrue);
      expect(members.reads, lessThanOrEqualTo(items.length * 2));
      const mismatched = DuplicateMember(entryId: 1, uri: 'content://test/2', sizeBytes: 3, dateModifiedMillis: null);
      for (final invalid in [mismatched, items.first]) {
        expect((await verify(group: group, keeper: items.first, deleteMembers: [invalid])).valid, isFalse);
      }
      expect(calls, 1, reason: 'neither crossed ID/URI pairs nor a selected keeper may reach native cleanup');
    });
  }

  test('empty verification is rejected without calling the platform', () async {
    var platformCalls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      platformCalls++;
      return null;
    });
    const keeper = DuplicateMember(entryId: 1, uri: 'content://test/1', sizeBytes: 3, dateModifiedMillis: null);
    const group = DuplicateGroup(id: 'group', sizeBytes: 3, digest: 'digest', members: [keeper]);

    final result = await DuplicateService().verifySelection(group: group, keeper: keeper, deleteMembers: const []);

    expect(result.valid, isFalse);
    expect(result.issues.single.code, 'invalid-selection');
    expect(platformCalls, 0);
  });

  test('keeper repeated as delete member is rejected without calling the platform', () async {
    var platformCalls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      platformCalls++;
      return null;
    });
    const keeper = DuplicateMember(entryId: 1, uri: 'content://test/1', sizeBytes: 3, dateModifiedMillis: null);
    const group = DuplicateGroup(id: 'group', sizeBytes: 3, digest: 'digest', members: [keeper]);

    final result = await DuplicateService().verifySelection(group: group, keeper: keeper, deleteMembers: const [keeper]);

    expect(result.valid, isFalse);
    expect(result.issues.single.code, 'invalid-selection');
    expect(platformCalls, 0);
  });

  test('platform scan error is surfaced and never replaced by an empty result', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'read-failed', message: 'cannot read media');
    });
    final entry = FakeMediaStoreService.newImage('DCIM', 'read-error');

    await expectLater(
      DuplicateService().scan([entry]),
      emitsError(isA<PlatformException>().having((error) => error.code, 'code', 'read-failed')),
    );
  });
}

class _CountedMembers extends ListBase<DuplicateMember> {
  new(this._items);

  final List<DuplicateMember> _items;
  int reads = 0;

  @override
  int get length => _items.length;

  @override
  set length(int value) => throw UnsupportedError('read only');

  @override
  DuplicateMember operator [](int index) {
    reads++;
    return _items[index];
  }

  @override
  void operator []=(int index, DuplicateMember value) => throw UnsupportedError('read only');
}
