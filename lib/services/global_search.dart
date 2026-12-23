import 'dart:convert';
import 'dart:ui';

import 'package:aves/model/device.dart';
import 'package:aves/model/entry/origins.dart';
import 'package:aves/model/entry/sort.dart';
import 'package:aves/model/favourites.dart';
import 'package:aves/model/filters/filters.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/services/common/channel.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/theme/format.dart';
import 'package:aves/utils/android_file_utils.dart';
import 'package:aves_model/aves_model.dart';
import 'package:collection/collection.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:intl/date_symbol_data_local.dart';

class GlobalSearch {
  static const _platform = AvesMethodChannel('deckers.thibault/aves/global_search');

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
}

@pragma('vm:entry-point')
Future<void> _init() async {
  WidgetsFlutterBinding.ensureInitialized();
  EquatableConfig.stringify = true;
  initPlatformServices();
  await androidFileUtils.init();
  await localMediaDb.init();
  await device.init();
  await mobileServices.init();
  await settings.init(monitorPlatformSettings: false, shouldSanitize: false);
  await reportService.init();
  videoMetadataFetcher.init();

  // `intl` initialization for date formatting
  await initializeDateFormatting();

  const _channel = AvesMethodChannel('deckers.thibault/aves/global_search_background');
  _channel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'getSuggestions':
        return await getGlobalSearchSuggestions(call.arguments);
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

Future<List<Map<String, String?>>> getGlobalSearchSuggestions(Object? args) async {
  if (args is! Map || args['query'] is! String) return [];
  final query = args['query'] as String;
  final suggestions = <Map<String, String?>>[];
  const limit = 9;
  try {
    // This background engine outlives a query. Do not use its cached privacy settings.
    await settings.reload();
    final hidden = <CollectionFilter>[];
    for (final raw in settings.getStringList(SettingKeys.hiddenFiltersKey) ?? <String>[]) {
      final map = jsonDecode(raw);
      final filter = CollectionFilter.fromJson(map);
      // Container filters normally skip unknown children. A partial privacy rule is unsafe here.
      if (filter == null || !const DeepCollectionEquality().equals(map, filter.toJsonMap())) return [];
      hidden.add(filter);
    }
    final vaultRoot = androidFileUtils.vaultRoot;
    if (vaultRoot.isEmpty) return [];
    if (hidden.isNotEmpty) await favourites.init();
    // Keep the common first query small. Skip long runs of hidden results in larger pages.
    var pageSize = limit;
    var offset = 0;
    while (suggestions.length < limit) {
      final entries = (await localMediaDb.searchLiveEntries(query, limit: pageSize, offset: offset)).toList();
      if (entries.isEmpty) break;
      try {
        final byId = {for (final entry in entries) entry.id: entry};
        final ids = byId.keys.toSet();
        for (final metadata in await localMediaDb.loadCatalogMetadataById(ids)) {
          byId[metadata.id]?.catalogMetadata = metadata;
        }
        if (hidden.isNotEmpty) {
          for (final address in await localMediaDb.loadAddressesById(ids)) {
            byId[address.id]?.addressDetails = address;
          }
        }
        entries.sort(AvesEntrySort.compareByDate);
        for (final entry in entries) {
          final path = entry.path;
          if (entry.trashed || entry.origin != EntryOrigins.mediaStoreContent || path == null || !pContext.isAbsolute(path) || path.startsWith(vaultRoot)) continue;
          if (hidden.any((filter) => filter.test(entry))) continue;
          final date = entry.bestDate;
          suggestions.add({
            'mimeType': entry.mimeType,
            'data': entry.uri,
            'title': entry.bestTitle,
            'subtitle': date != null ? formatDateTime(date, settings.avesLocale, args['use24hour']) : null,
            'iconUri': entry.uri,
          });
          if (suggestions.length == limit) break;
        }
      } finally {
        entries.forEach((entry) => entry.dispose());
      }
      if (entries.length < pageSize) break;
      offset += entries.length;
      pageSize = 256;
    }
  } catch (error, stack) {
    // The platform still offers its search shortcut when visibility cannot be established.
    await reportService.recordError(error, stack);
    return [];
  }
  return suggestions;
}
