import 'dart:async';
import 'dart:collection';

import 'package:aves/model/duplicates/duplicate_models.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/services/common/channel.dart';
import 'package:collection/collection.dart';
import 'package:flutter/services.dart';

final duplicateService = DuplicateService();

class DuplicateService {
  static const _channel = AvesMethodChannel('deckers.thibault/aves/duplicates');

  Completer<String?>? _starting;
  bool _cancelStarting = false;
  String? _jobId;

  Stream<DuplicateScanEvent> scan(Iterable<AvesEntry> entries, {bool onlyNew = false}) => _start(entries, false, onlyNew);

  Stream<DuplicateScanEvent> scanSimilar(Iterable<AvesEntry> entries, {bool onlyNew = false}) => _start(entries, true, onlyNew);

  Stream<DuplicateScanEvent> _start(Iterable<AvesEntry> entries, bool similar, bool onlyNew) async* {
    final starting = Completer<String?>();
    if (_starting != null) throw StateError('正在启动扫描');
    _starting = starting;
    _cancelStarting = false;
    _jobId = null;
    // Cancellation can arrive before the worker ID is returned.
    starting.future.ignore();
    String? uploadId;
    try {
      // Freeze mutable entries and the visible selection before yielding between batches.
      final batches = Queue.of(entries.map(DuplicateMember.fromEntry).slices(256));
      if (batches.isEmpty) batches.add(const []);
      while (batches.isNotEmpty) {
        final members = <Map<String, Object?>>[];
        final issues = <Map<String, Object?>>[];
        for (final member in batches.removeFirst()) {
          if (member.sizeBytes < 0) {
            issues.add({'entryId': member.entryId, 'uri': member.uri, 'code': 'invalid-size', 'message': '媒体大小未知'});
          } else {
            members.add(member.toMap());
          }
        }
        final id = await _channel.invokeMethod<String>(similar ? 'scanSimilar' : 'scan', {
          'members': members,
          'issues': issues,
          'onlyNew': onlyNew,
          'more': batches.isNotEmpty,
          'uploadId': ?uploadId,
        });
        if (id == null || (uploadId != null && id != uploadId)) throw StateError('扫描任务未创建');
        if (_cancelStarting && batches.isNotEmpty) {
          uploadId = null;
          await _channel.invokeMethod('discardScanUpload', {'id': id});
          break;
        }
        uploadId = id;
      }
      final id = uploadId;
      _jobId = id;
      starting.complete(id);
    } catch (error, stack) {
      starting.completeError(error, stack);
      if (uploadId != null) await _channel.invokeMethod('discardScanUpload', {'id': uploadId});
      rethrow;
    } finally {
      _starting = null;
    }
    if (uploadId == null) {
      yield const DuplicateScanCompleted(DuplicateScanResult(groups: [], issues: [], cancelled: true));
    } else {
      yield* watch(uploadId);
    }
  }

  Future<List<Map>> history() async => (await _channel.invokeListMethod<Map>('scanHistory')) ?? [];

  Stream<DuplicateScanEvent> watch(String id) async* {
    _jobId = id;
    final groups = <DuplicateGroup>[];
    final issues = <DuplicateIssue>[];
    int? offset;
    while (true) {
      final data = await _channel.invokeMapMethod('scanStatus', {'id': id, 'offset': ?offset});
      if (data == null) throw StateError('读取扫描状态失败');
      if (data.containsKey('groups')) {
        final page = DuplicateScanResult.fromMap(data);
        if (page.cancelled || (offset == null && data['nextOffset'] == null)) {
          yield DuplicateScanCompleted(page);
          return;
        }
        for (final group in page.groups) {
          // Consecutive slices of the same group must share a single keeper and selection.
          if (groups.isNotEmpty && groups.last.id == group.id) {
            groups.last.members.addAll(group.members);
            groups.last.frames.addAll(group.frames);
          } else {
            groups.add(group);
          }
        }
        issues.addAll(page.issues);
        final next = data['nextOffset'] as int?;
        if (next == null) {
          yield DuplicateScanCompleted(DuplicateScanResult(groups: groups, issues: issues, cancelled: false));
          return;
        }
        if (next <= (offset ?? 0)) throw StateError('扫描报告分页位置无效');
        offset = next;
        continue;
      }
      if (offset != null) throw StateError('扫描报告不完整');
      yield DuplicateScanProgress(processed: data['processed'] as int, total: data['total'] as int, stage: data['stage'] as String);
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Future<void> cancel() async {
    final starting = _starting;
    if (starting != null) _cancelStarting = true;
    final id = starting == null ? _jobId : await starting.future;
    if (id != null) await _channel.invokeMethod('cancel', {'id': id});
  }

  Future<Uint8List?> preview(DuplicateMember member, int timeMillis) => _channel.invokeMethod<Uint8List>('samplePreview', {'member': member.toMap(), 'timeMillis': timeMillis});

  bool _validSelection(DuplicateGroup group, List<DuplicateMember> members) {
    if (members.length < 2 || members.length > group.members.length) return false;
    final candidates = {for (final member in group.members) (member.entryId, member.uri)};
    final ids = <int>{};
    final uris = <String>{};
    return members.every((member) => ids.add(member.entryId) && uris.add(member.uri) && candidates.contains((member.entryId, member.uri)));
  }

  Future<DuplicateVerification> verifySelection({
    required DuplicateGroup group,
    required DuplicateMember keeper,
    required Iterable<DuplicateMember> deleteMembers,
  }) async {
    final members = <DuplicateMember>[keeper, ...deleteMembers];
    if (!_validSelection(group, members)) {
      return const DuplicateVerification(
        valid: false,
        issues: [
          DuplicateIssue(
            entryId: -1,
            uri: '',
            code: 'invalid-selection',
            message: '保留项或待删除项不属于该重复组',
          ),
        ],
      );
    }
    final result = await _channel.invokeMethod(
      'verifySelection',
      <String, Object?>{
        'expectedDigest': group.digest,
        'expectedSizeBytes': group.sizeBytes,
        'members': members.map((member) => member.toMap()).toList(growable: false),
      },
    );
    return DuplicateVerification.fromMap(result as Map);
  }

  Future<DuplicateVerification> verifySimilarSelection({
    required DuplicateGroup group,
    required DuplicateMember keeper,
    required Iterable<DuplicateMember> deleteMembers,
  }) async {
    final members = <DuplicateMember>[keeper, ...deleteMembers];
    if (group.fragment || group.kind == 'exact' || !_validSelection(group, members)) {
      return const DuplicateVerification(
        valid: false,
        issues: [
          DuplicateIssue(
            entryId: -1,
            uri: '',
            code: 'invalid-selection',
            message: '保留项或待删除项不属于该相似组',
          ),
        ],
      );
    }
    final result = await _channel.invokeMethod(
      'verifySimilarSelection',
      <String, Object?>{
        'expectedKind': group.kind,
        'expectedHighConfidence': group.highConfidence,
        'expectedScore': group.similarityScore,
        'expectedMatchedFrames': group.matchedFrames,
        'expectedTotalFrames': group.totalFrames,
        'members': members.map((member) => member.toMap()).toList(growable: false),
      },
    );
    return DuplicateVerification.fromMap(result as Map);
  }
}
