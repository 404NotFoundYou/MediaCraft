import 'package:aves/model/duplicates/duplicate_models.dart';
import 'package:aves/services/duplicate_service.dart';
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
