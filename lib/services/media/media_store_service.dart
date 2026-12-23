import 'dart:async';

import 'package:aves/model/entry/entry.dart';
import 'package:aves/services/common/channel.dart';
import 'package:aves/services/common/services.dart';
import 'package:flutter/services.dart';

abstract class MediaStoreService {
  Future<List<int>> checkObsoleteContentIds(List<int> knownContentIds);

  Future<({List<int> removed, List<int> moved})> checkKnownEntries(Map<int, String?> knownPathById, {bool scoped = false});

  Future<List<String>> getChangedUris(Map<String, int?> sinceGenerationByVolume);

  Future<Map<String, int>?> getGenerationByVolume();

  // knownEntries: map of contentId -> dateModifiedMillis
  Stream<AvesEntry> getEntries(Map<int?, int?> knownEntries, {String? directory, Map<int, int?> knownSizes = const {}});

  // returns media URI
  Future<Uri?> scanFile(String path, String mimeType);
}

class PlatformMediaStoreService implements MediaStoreService {
  static const _platform = AvesMethodChannel('deckers.thibault/aves/media_store');
  static final _stream = AvesStreamsChannel('deckers.thibault/aves/media_store_stream');

  @override
  Future<List<int>> checkObsoleteContentIds(List<int> knownContentIds) async {
    if (knownContentIds.isEmpty) return [];
    final result = await _platform.invokeMethod('checkObsoleteContentIds', <String, Object?>{
      'knownContentIds': knownContentIds,
    });
    return (result as List).cast<int>();
  }

  @override
  Future<({List<int> removed, List<int> moved})> checkKnownEntries(Map<int, String?> knownPathById, {bool scoped = false}) async {
    if (knownPathById.isEmpty) return (removed: <int>[], moved: <int>[]);
    final result = await _platform.invokeMethod('checkKnownEntries', <String, Object?>{
      'knownPathById': knownPathById,
      'scoped': scoped,
    }) as Map;
    return (removed: (result['removed'] as List).cast<int>(), moved: (result['moved'] as List).cast<int>());
  }

  @override
  Future<List<String>> getChangedUris(Map<String, int?> sinceGenerationByVolume) async {
    final result = await _platform.invokeMethod('getChangedUris', <String, Object?>{
      'sinceGenerationByVolume': sinceGenerationByVolume,
    });
    return (result as List).cast<String>();
  }

  @override
  Future<Map<String, int>?> getGenerationByVolume() async {
    final result = await _platform.invokeMethod('getGenerationByVolume');
    return (result as Map?)?.cast<String, int>();
  }

  @override
  Stream<AvesEntry> getEntries(Map<int?, int?> knownEntries, {String? directory, Map<int, int?> knownSizes = const {}}) {
    try {
      return _stream
          .receiveBroadcastStream(<String, Object?>{
            'knownEntries': knownEntries,
            'knownSizes': knownSizes,
            'directory': directory,
          })
          .where((event) => event is Map)
          .map((event) {
            final fields = event as Map;
            AvesEntry.normalizeMimeTypeFields(fields);
            return AvesEntry.fromMap(fields);
          });
    } on PlatformException catch (e, stack) {
      reportService.recordError(e, stack);
      return Stream.error(e);
    }
  }

  // returns media URI
  @override
  Future<Uri?> scanFile(String path, String mimeType) async {
    try {
      final result = await _platform.invokeMethod('scanFile', <String, Object?>{
        'mimeType': mimeType,
        'path': path,
      });
      if (result != null) return Uri.tryParse(result);
    } on PlatformException catch (e, stack) {
      await reportService.recordError(e, stack);
    }
    return null;
  }
}
