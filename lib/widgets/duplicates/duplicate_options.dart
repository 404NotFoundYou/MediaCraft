import 'dart:convert';
import 'dart:io';

import 'package:aves/l10n/l10n.dart';
import 'package:aves/model/duplicates/duplicate_models.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/extensions/favourites.dart';
import 'package:aves/widgets/common/extensions/build_context.dart';
import 'package:flutter/material.dart';

class DuplicateFilters {
  const new({this.album, this.directory = '', this.dates, this.minMiB, this.maxMiB, this.onlyNew = false});
  final String? album;
  final String directory;
  final DateTimeRange? dates;
  final double? minMiB, maxMiB;
  final bool onlyNew;

  bool accepts(AvesEntry entry) {
    if (album != null && entry.directory != album) return false;
    final folder = directory.trim().replaceFirst(RegExp(r'/+$'), '');
    if (folder.isNotEmpty && entry.directory != folder && !(entry.directory?.startsWith('$folder/') ?? false)) return false;
    final date = entry.bestDate;
    if (dates case final range?) {
      final end = range.end;
      if (date == null || date.isBefore(range.start) || !date.isBefore(DateTime(end.year, end.month, end.day + 1))) return false;
    }
    final bytes = entry.sizeBytes;
    return (minMiB == null || bytes != null && bytes >= minMiB! * 1048576) && (maxMiB == null || bytes != null && bytes <= maxMiB! * 1048576);
  }
}

enum DuplicateKeeper {
  first,
  resolution,
  largest,
  newest,
  favourite,
  directory;

  String label(AppLocalizations l10n) => switch (this) {
    first => l10n.duplicateFirst,
    resolution => l10n.duplicateResolution,
    largest => l10n.duplicateLargest,
    newest => l10n.duplicateNewest,
    favourite => l10n.duplicateFavourite,
    directory => l10n.duplicateDirectory,
  };

  int? choose(List<AvesEntry> entries, String folder) {
    num rank(AvesEntry e) => switch (this) {
      first => 0,
      resolution => e.width * e.height,
      largest => e.sizeBytes ?? -1,
      newest => e.bestDate?.millisecondsSinceEpoch ?? -1,
      favourite => e.isFavourite ? 1 : 0,
      directory => folder.isNotEmpty && (e.directory == folder || (e.directory?.startsWith('$folder/') ?? false)) ? 1 : 0,
    };
    return entries.isEmpty ? null : entries.reduce((a, b) => rank(b) > rank(a) ? b : a).id;
  }
}

Iterable<String> duplicateReportChunks(DuplicateScanResult result, {required bool csv}) sync* {
  final unsafeCell = RegExp(r'^\s*[=+@\-\t\r]');
  String cell(Object? value) {
    var text = value?.toString() ?? '';
    if (value is String && unsafeCell.hasMatch(text)) text = "'$text";
    return '"${text.replaceAll('"', '""')}"';
  }

  Iterable<Map<String, Object?>> rows() sync* {
    for (final group in result.groups) {
      for (final member in group.members) {
        yield {'group': group.id, 'kind': group.fragment ? 'clip' : group.kind, 'score': group.similarityScore, 'id': member.entryId, 'uri': member.uri, 'path': member.path, 'bytes': member.sizeBytes, 'error': null};
      }
    }
    for (final issue in result.issues) {
      yield {'group': null, 'kind': 'issue', 'score': null, 'id': issue.entryId, 'uri': issue.uri, 'path': null, 'bytes': null, 'error': '${issue.code} ${issue.message}'};
    }
  }

  final buffer = StringBuffer(csv ? 'group,kind,score,id,uri,path,bytes,error' : '{"cancelled":${result.cancelled},"rows":[');
  var first = true;
  for (final row in rows()) {
    if (csv) {
      buffer.write('\r\n${row.values.map(cell).join(',')}');
    } else {
      if (!first) buffer.write(',');
      buffer.write(jsonEncode(row));
    }
    first = false;
    if (buffer.length >= 32768) {
      yield buffer.toString();
      buffer.clear();
    }
  }
  if (!csv) buffer.write(']}');
  if (buffer.isNotEmpty) yield buffer.toString();
}

Future<void> writeDuplicateReport(File file, DuplicateScanResult result, {required bool csv}) async {
  final sink = file.openWrite();
  try {
    await sink.addStream(Stream.fromIterable(duplicateReportChunks(result, csv: csv)).transform(utf8.encoder));
  } finally {
    await sink.close();
  }
}

Future<DuplicateFilters?> chooseDuplicateFilters(BuildContext context, DuplicateFilters current, Iterable<String> albums) async {
  final form = GlobalKey<FormState>();
  String? album = current.album;
  var folder = current.directory, onlyNew = current.onlyNew;
  var dates = current.dates;
  var minSize = current.minMiB?.toString() ?? '', maxSize = current.maxMiB?.toString() ?? '';
  final choices = {...albums, ?album}.toList()..sort();
  return showDialog<DuplicateFilters>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, refresh) {
        TextFormField sizeField(bool minimum) => TextFormField(
          initialValue: minimum ? minSize : maxSize,
          decoration: InputDecoration(labelText: minimum ? context.l10n.duplicateMinSize : context.l10n.duplicateMaxSize),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          onChanged: (text) => minimum ? minSize = text : maxSize = text,
          validator: (text) {
            if (text == null || text.trim().isEmpty) return null;
            final value = double.tryParse(text.trim());
            if (value == null || !value.isFinite || value < 0) return context.l10n.duplicateSizeInvalid;
            if (!minimum && value < (double.tryParse(minSize) ?? 0)) return context.l10n.duplicateSizeOrder;
            return null;
          },
        );
        return AlertDialog(
          title: Text(context.l10n.duplicateFilter),
          content: SingleChildScrollView(
            child: Form(
              key: form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButton<String>(
                    isExpanded: true,
                    hint: Text(context.l10n.duplicateAllAlbums),
                    value: album,
                    items: [
                      DropdownMenuItem(child: Text(context.l10n.duplicateAllAlbums)),
                      for (final dir in choices)
                        DropdownMenuItem(
                          value: dir,
                          child: Text(dir, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: (v) => refresh(() => album = v),
                  ),
                  TextFormField(
                    initialValue: folder,
                    decoration: InputDecoration(labelText: context.l10n.duplicateFolder),
                    onChanged: (v) => folder = v,
                  ),
                  sizeField(true),
                  sizeField(false),
                  TextButton(
                    onPressed: () async {
                      final range = await showDateRangePicker(context: context, firstDate: DateTime(1800), lastDate: DateTime(2200), initialDateRange: dates);
                      if (range != null && context.mounted) refresh(() => dates = range);
                    },
                    child: Text(dates == null ? context.l10n.duplicateDateRange : '${dates!.start.toLocal().toString().split(' ').first} — ${dates!.end.toLocal().toString().split(' ').first}'),
                  ),
                  CheckboxListTile(contentPadding: EdgeInsets.zero, title: Text(context.l10n.duplicateOnlyNew), value: onlyNew, onChanged: (v) => refresh(() => onlyNew = v ?? false)),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, const DuplicateFilters()), child: Text(context.l10n.resetTooltip)),
            TextButton(onPressed: () => Navigator.pop(context), child: Text(context.l10n.cancelTooltip)),
            FilledButton(
              onPressed: () {
                if (form.currentState!.validate()) Navigator.pop(context, DuplicateFilters(album: album, directory: folder.trim(), dates: dates, minMiB: double.tryParse(minSize), maxMiB: double.tryParse(maxSize), onlyNew: onlyNew));
              },
              child: Text(context.l10n.applyTooltip),
            ),
          ],
        );
      },
    ),
  );
}
