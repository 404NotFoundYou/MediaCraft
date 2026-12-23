import 'package:aves/model/duplicates/duplicate_models.dart';
import 'package:aves/services/duplicate_service.dart';
import 'package:aves/widgets/common/extensions/build_context.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

Future<void> showDuplicateFrames(BuildContext context, DuplicateGroup group, DuplicateService service) {
  final reference = group.members.first;
  final rows = [
    for (final member in group.members.skip(1))
      for (final frame in group.frames[member.entryId] ?? []) (member: member, frame: frame),
  ];
  final cache = <(int, int), Future<Uint8List?>>{};
  Future<Uint8List?> preview(DuplicateMember member, int time) {
    final key = (member.entryId, time);
    final image = cache.remove(key) ?? service.preview(member, time);
    if (cache.length >= 32) cache.remove(cache.keys.first);
    return cache[key] = image;
  }

  Widget thumb(DuplicateMember member, int time) => Column(
    children: [
      FutureBuilder<Uint8List?>(
        future: preview(member, time),
        builder: (context, state) {
          final bytes = state.data;
          return SizedBox(
            width: 80,
            height: 58,
            child: bytes != null ? Image.memory(bytes, fit: BoxFit.contain) : Center(child: Text(state.connectionState == ConnectionState.done ? context.l10n.duplicateReadFailed : context.l10n.duplicateReadingFrame)),
          );
        },
      ),
      Text(context.l10n.duplicateSeconds((time / 1000).toStringAsFixed(2))),
    ],
  );
  return showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(group.fragment ? context.l10n.duplicateClips : context.l10n.duplicateSamples),
      content: SizedBox(
        width: 390,
        height: 400,
        child: ListView.builder(
          itemCount: rows.length,
          itemBuilder: (context, index) {
            final row = rows[index];
            return Semantics(
              label: context.l10n.duplicateFrameLabel(reference.entryId, row.member.entryId),
              child: Column(
                children: [
                  if (index == 0 || rows[index - 1].member != row.member) Text(context.l10n.duplicateFramePaths(reference.path ?? reference.uri, row.member.path ?? row.member.uri), maxLines: 4, overflow: TextOverflow.ellipsis),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(child: thumb(reference, row.frame.reference)),
                      Text(row.frame.matched ? context.l10n.duplicateMatch : context.l10n.duplicateDifferent),
                      Flexible(child: thumb(row.member, row.frame.member)),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(context.l10n.duplicateClose))],
    ),
  );
}
