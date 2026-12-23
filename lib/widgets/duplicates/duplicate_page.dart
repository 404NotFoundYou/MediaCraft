import 'dart:async';
import 'dart:io';

import 'package:aves/services/common/services.dart';
import 'package:aves/widgets/duplicates/duplicate_options.dart';
import 'package:aves/widgets/duplicates/duplicate_frames.dart';

import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/extensions/props.dart';
import 'package:aves/l10n/l10n.dart';
import 'package:aves/model/duplicates/duplicate_models.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/services/duplicate_service.dart';
import 'package:aves/utils/file_utils.dart';
import 'package:aves/widgets/collection/entry_set_action_delegate.dart';
import 'package:aves/widgets/common/basic/scaffold.dart';
import 'package:aves/widgets/common/extensions/build_context.dart';
import 'package:aves/widgets/common/thumbnail/image.dart';
import 'package:aves/widgets/duplicates/duplicate_selection.dart';
import 'package:aves_model/aves_model.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

enum DuplicateScanScope { all, photos, videos }

enum DuplicateScanMode { exact, similar }

typedef DuplicateMoveAction = Future<bool> Function(
  BuildContext context, {
  required Set<AvesEntry> entries,
  required Future<bool> Function() beforeMove,
});

class DuplicatePage extends StatefulWidget {
  static const routeName = '/duplicates';

  const new({super.key, required this.source, required this.service, this.moveAction = _moveToBin});

  final CollectionSource source;
  final DuplicateService service;
  final DuplicateMoveAction moveAction;

  static Future<bool> _moveToBin(
    BuildContext context, {
    required Set<AvesEntry> entries,
    required Future<bool> Function() beforeMove,
  }) => EntrySetActionDelegate().doMove(
    context,
    moveType: MoveType.toBin,
    entries: entries,
    preserveFileBytes: true,
    beforeMove: beforeMove,
  );

  @override
  State<DuplicatePage> createState() => _DuplicatePageState();
}

class _DuplicatePageState extends State<DuplicatePage> {
  DuplicateScanMode _mode = DuplicateScanMode.exact;
  DuplicateScanScope _scope = DuplicateScanScope.all;
  StreamSubscription<DuplicateScanEvent>? _scanSubscription;
  DuplicateScanProgress? _progress;
  DuplicateScanResult? _result;
  Object? _scanError;
  bool _scanning = false;
  bool _fromHistory = false;
  bool _submitting = false;
  bool _exporting = false;
  DuplicateSelection? _selection;

  DuplicateFilters _filters = const DuplicateFilters();
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_restoreLatest());
  }

  Future<void> _restoreLatest() async {
    final generation = _generation;
    try {
      final history = await widget.service.history();
      if (mounted && generation == _generation && history.isNotEmpty) await _openJob(history.first);
    } catch (error) {
      if (mounted && generation == _generation) setState(() => _scanError = error);
    }
  }

  @override
  void dispose() {
    _scanSubscription?.cancel();
    _generation++;
    super.dispose();
  }

  Iterable<AvesEntry> get _scanEntries {
    final entries = widget.source.visibleEntries.where(
      (entry) => !entry.trashed && _filters.accepts(entry),
    );
    return switch (_scope) {
      DuplicateScanScope.all => entries.where(
        (entry) => entry.isImage || entry.isVideo,
      ),
      DuplicateScanScope.photos => entries.where(
        (entry) => entry.isImage && !entry.isVideo,
      ),
      DuplicateScanScope.videos => entries.where((entry) => entry.isVideo),
    };
  }

  Future<void> _startScan() async {
    if (_scanning || _submitting || !widget.source.isReady) return;
    final scan = _mode == DuplicateScanMode.exact ? widget.service.scan(_scanEntries, onlyNew: _filters.onlyNew) : widget.service.scanSimilar(_scanEntries, onlyNew: _filters.onlyNew);
    await _listen(scan);
  }

  Future<void> _openJob(Map job) async {
    _mode = job['mode'] == 'scan' ? DuplicateScanMode.exact : DuplicateScanMode.similar;
    await _listen(widget.service.watch(job['id'] as String), fromHistory: true);
  }

  Future<void> _listen(Stream<DuplicateScanEvent> scan, {bool fromHistory = false}) async {
    final generation = ++_generation;
    await _scanSubscription?.cancel();
    if (!mounted || generation != _generation) return;
    setState(() {
      _scanning = true;
      _fromHistory = fromHistory;
      _scanError = null;
      _progress = null;
      _result = null;
      _selection = null;
    });
    _scanSubscription = scan.asyncMap((event) async {
      if (event is DuplicateScanCompleted) await widget.source.waitUntilReady();
      return event;
    }).listen(
      (event) {
        if (!mounted || generation != _generation) return;
        switch (event) {
          case DuplicateScanProgress():
            setState(() => _progress = event);
          case DuplicateScanCompleted():
            setState(() {
              _scanning = false;
              _result = _visibleResult(event.result);
              _selection = DuplicateSelection(_result!.groups);
            });
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!mounted || generation != _generation) return;
        setState(() {
          _scanning = false;
          _scanError = error;
        });
      },
      onDone: () {
        if (mounted && generation == _generation && _scanning) setState(() => _scanning = false);
      },
    );
  }

  Future<void> _cancelScan() async {
    try {
      await widget.service.cancel();
    } catch (error) {
      if (mounted) await _showOperationError(context.l10n.duplicateCancelFailed, _errorMessage(error));
    }
  }

  DuplicateScanResult _visibleResult(DuplicateScanResult result) {
    final visible = {
      for (final entry in widget.source.visibleEntries)
        if (!entry.trashed) entry.id: entry.uri,
    };
    return DuplicateScanResult(cancelled: result.cancelled, groups: result.groups.where((g) => g.members.every((m) => visible[m.entryId] == m.uri)).toList(), issues: result.issues.where((i) => visible[i.entryId] == i.uri).toList());
  }

  Future<void> _menu(String action) async {
    try {
      if (action == 'history') {
        final jobs = await widget.service.history();
        if (!mounted) return;
        final chosen = await showDialog<Map>(
          context: context,
          builder: (context) => SimpleDialog(
            title: Text(context.l10n.duplicateRecent),
            children: [
              if (jobs.isEmpty) ListTile(title: Text(context.l10n.duplicateNoHistory)),
              for (final job in jobs)
                SimpleDialogOption(onPressed: () => Navigator.pop(context, job), child: Text('${job['mode'] == 'scan' ? context.l10n.duplicateExact : context.l10n.duplicateSimilar} · ${DateTime.fromMillisecondsSinceEpoch(job['created'] as int).toString().split('.').first}')),
            ],
          ),
        );
        if (chosen != null && mounted) await _openJob(chosen);
      } else if (action == 'filters') {
        final value = await chooseDuplicateFilters(context, _filters, widget.source.visibleEntries.map((e) => e.directory).nonNulls);
        if (mounted && value != null) {
          setState(() {
            _generation++;
            _filters = value;
            _result = null;
            _selection = null;
            _scanError = null;
          });
        }
      } else if (action == 'json' || action == 'csv') {
        if (_exporting) return;
        setState(() => _exporting = true);
        Directory? directory;
        try {
          final report = _visibleResult(_result!);
          directory = await Directory.systemTemp.createTemp('duplicate-report-');
          final file = File('${directory.path}/report.$action');
          await writeDuplicateReport(file, report, csv: action == 'csv');
          if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
          final saved = await storageService.copyFile(basename: 'MediaCraft-${DateTime.now().millisecondsSinceEpoch}', mimeType: action == 'csv' ? 'text/csv' : 'application/json', sourceUri: file.uri.toString());
          if (mounted && saved != null) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(saved ? context.l10n.duplicateExported : context.l10n.duplicateExportFailed)));
        } finally {
          if (mounted) setState(() => _exporting = false);
          await directory?.delete(recursive: true);
        }
      } else {
        final policy = DuplicateKeeper.values.byName(action);
        var folder = '';
        if (policy == DuplicateKeeper.directory) {
          final folders = widget.source.visibleEntries.map((v) => v.directory).nonNulls.toSet().toList()..sort();
          final selected = await showDialog<String>(
            context: context,
            builder: (context) => SimpleDialog(
              title: Text(context.l10n.duplicatePreferredDirectory),
              children: [for (final path in folders) SimpleDialogOption(onPressed: () => Navigator.pop(context, path), child: Text(path))],
            ),
          );
          if (selected == null || !mounted) return;
          folder = selected;
        }
        setState(() {
          for (final group in _result!.groups.where((g) => !g.fragment)) {
            final keeper = policy.choose(_entriesFor(group), folder);
            if (keeper != null) _selection?.keep(group.id, keeper);
          }
        });
      }
    } catch (error) {
      if (mounted) await _showOperationError(context.l10n.duplicateOperationFailed, _errorMessage(error));
    }
  }

  void _changeMode(DuplicateScanMode mode) {
    if (_mode == mode) return;
    _generation++;
    setState(() {
      _mode = mode;
      _progress = null;
      _result = null;
      _selection = null;
      _scanError = null;
    });
  }

  List<AvesEntry> _entriesFor(DuplicateGroup group) =>
      group.members.map((member) => widget.source.getEntryById(member.entryId)).whereType<AvesEntry>().where((entry) => !entry.trashed && widget.source.visibleEntries.contains(entry)).toList(growable: false);

  Set<AvesEntry> get _selectedEntries {
    final ids = _selection?.selectedIds ?? const <int>{};
    return ids.map(widget.source.getEntryById).whereType<AvesEntry>().where((entry) => !entry.trashed && widget.source.visibleEntries.contains(entry)).toSet();
  }

  Future<void> _reviewAndDelete() async {
    final result = _result;
    if (result == null || _selectedEntries.isEmpty || _submitting) return;
    if (!settings.enableBin) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(context.l10n.duplicateEnableBin),
          content: Text(context.l10n.duplicateBinExplanation),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: Text(context.l10n.duplicateGotIt)),
          ],
        ),
      );
      return;
    }

    final selection = _selection;
    if (selection == null) return;
    final selectionSnapshot = selection.snapshot();
    final expectedMembers = {
      for (final group in result.groups)
        for (final member in group.members) member.entryId: member,
    };
    final involvedIds = {
      ...selectionSnapshot.selectedIds,
      for (final groupId in selectionSnapshot.selected.keys)
        if (selectionSnapshot.selected[groupId]!.isNotEmpty && selectionSnapshot.keepers[groupId] != null) selectionSnapshot.keepers[groupId]!,
    };
    final initialStateIssue = _validateCurrentEntries(involvedIds, expectedMembers);
    if (initialStateIssue != null) {
      await _showOperationError(context.l10n.duplicateResultsChanged, initialStateIssue);
      return;
    }
    final selectedEntriesSnapshot = <AvesEntry>{};
    for (final id in selectionSnapshot.selectedIds) {
      final entry = widget.source.getEntryById(id);
      if (entry == null) {
        await _showOperationError(context.l10n.duplicateResultsChanged, context.l10n.duplicateMissing(id.toString()));
        return;
      }
      selectedEntriesSnapshot.add(entry);
    }
    final selectedBytesSnapshot = selectedEntriesSnapshot.fold(0, (sum, entry) => sum + (entry.sizeBytes ?? 0));
    if (selectedEntriesSnapshot.isEmpty) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.duplicateConfirm),
        content: Text(
          context.l10n.duplicateConfirmDetails(
            _mode == DuplicateScanMode.exact ? context.l10n.duplicateExactFiles : context.l10n.duplicateSimilarFiles,
            selectedEntriesSnapshot.length,
            formatFileSize(settings.avesLocale, selectedBytesSnapshot),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.cancelTooltip),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.duplicateContinue),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final entriesForMove = {...selectedEntriesSnapshot};
    setState(() => _submitting = true);
    var operationFinished = false;
    try {
      operationFinished = await widget.moveAction(
        context,
        entries: entriesForMove,
        beforeMove: () => _verifyBeforeMove(
          result: result,
          selection: selectionSnapshot,
          involvedIds: involvedIds,
          expectedMembers: expectedMembers,
          entriesForMove: entriesForMove,
        ),
      );
    } catch (error) {
      if (mounted) await _showOperationError(context.l10n.duplicateCleanupFailed, context.l10n.duplicateCleanupError(_errorMessage(error)));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
    if (!operationFinished || !mounted) return;
    // History records do not contain the original album, scope or filters.
    if (_fromHistory) {
      setState(() {
        _result = null;
        _selection = null;
      });
    } else {
      await _startScan();
    }
  }

  Future<bool> _verifyBeforeMove({
    required DuplicateScanResult result,
    required DuplicateSelectionSnapshot selection,
    required Set<int> involvedIds,
    required Map<int, DuplicateMember> expectedMembers,
    required Set<AvesEntry> entriesForMove,
  }) async {
    final stateIssue = _validateCurrentEntries(involvedIds, expectedMembers);
    if (stateIssue != null) {
      if (mounted) await _showOperationError(context.l10n.duplicateResultsChanged, stateIssue);
      return false;
    }

    final l10n = context.l10n;
    final verificationIssues = <String>[];
    for (final group in result.groups) {
      final selectedIds = selection.selected[group.id] ?? const <int>{};
      if (selectedIds.isEmpty) continue;
      final keeperId = selection.keepers[group.id];
      if (keeperId == null || selectedIds.contains(keeperId)) {
        verificationIssues.add(l10n.duplicateNoKeeper(group.id));
        continue;
      }
      final membersById = {for (final member in group.members) member.entryId: member};
      final keeperMember = membersById[keeperId];
      final deleteMembers = selectedIds.map((id) => membersById[id]).whereType<DuplicateMember>().toList(growable: false);
      if (keeperMember == null || deleteMembers.length != selectedIds.length) {
        verificationIssues.add(l10n.duplicateSelectionChanged(group.id));
        continue;
      }
      final verification = _mode == DuplicateScanMode.exact
          ? await widget.service.verifySelection(group: group, keeper: keeperMember, deleteMembers: deleteMembers)
          : await widget.service.verifySimilarSelection(group: group, keeper: keeperMember, deleteMembers: deleteMembers);
      if (!verification.valid) {
        if (verification.issues.isEmpty) {
          verificationIssues.add(l10n.duplicateFailedGroup(group.id));
        } else {
          verificationIssues.addAll(verification.issues.map((issue) => _issueMessage(l10n, issue)));
        }
      }
    }
    if (verificationIssues.isNotEmpty) {
      if (mounted) await _showOperationError(context.l10n.duplicateVerificationFailed, verificationIssues.join('\n'));
      return false;
    }
    if (!mounted) return false;
    final finalStateIssue = _validateCurrentEntries(involvedIds, expectedMembers);
    if (finalStateIssue != null) {
      await _showOperationError(context.l10n.duplicateResultsChanged, finalStateIssue);
      return false;
    }
    entriesForMove
      ..clear()
      ..addAll(selection.selectedIds.map(widget.source.getEntryById).whereType<AvesEntry>());
    return true;
  }

  String? _validateCurrentEntries(Set<int> entryIds, Map<int, DuplicateMember> expectedMembers) {
    for (final id in entryIds) {
      final expected = expectedMembers[id];
      final current = widget.source.getEntryById(id);
      if (expected == null || current == null) return context.l10n.duplicateMissing(id.toString());
      if (!widget.source.visibleEntries.contains(current)) return context.l10n.duplicateHidden;
      if (_mode == DuplicateScanMode.similar &&
          (current.width != expected.width ||
              current.height != expected.height ||
              current.rotationDegrees != expected.rotationDegrees ||
              current.isFlipped != expected.isFlipped ||
              current.pageId != expected.pageId ||
              current.mimeType != expected.mimeType ||
              ((current.durationMillis ?? 0) > 0 && current.durationMillis != expected.durationMillis))) {
        return context.l10n.duplicateVisualChanged;
      }
      if (current.trashed) return context.l10n.duplicateTrashed(current.uri);
      if (current.uri != expected.uri) return context.l10n.duplicateMoved(id.toString());
      if (current.sizeBytes != expected.sizeBytes) return context.l10n.duplicateResized(current.uri);
      if (current.dateModifiedMillis != expected.dateModifiedMillis) return context.l10n.duplicateModified(current.uri);
    }
    return null;
  }

  String _errorMessage(Object error) {
    final l10n = context.l10n;
    if (error is PlatformException && error.code == 'report-too-large') return l10n.duplicateTooLarge;
    if (l10n.localeName.startsWith('zh')) return error is PlatformException ? error.message ?? error.code : error.toString();
    return l10n.duplicateTryAgain;
  }

  String _issueMessage(AppLocalizations l10n, DuplicateIssue issue) {
    if (l10n.localeName.startsWith('zh')) return issue.message;
    return switch (issue.code) {
      'invalid-size' => l10n.duplicateInvalidSize,
      'duplicate-input' => l10n.duplicateSameInput,
      'invalid-selection' => l10n.duplicateInvalidSelection,
      'read-failed' || 'similar-read-failed' || 'verify-read-failed' => l10n.duplicateReadFailed,
      _ => l10n.duplicateChanged,
    };
  }

  Future<void> _showOperationError(String title, String message) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(child: Text(message)),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(context.l10n.duplicateGotIt))],
    ),
  );

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.source.stateNotifier,
    builder: (context, state, _) {
      if (state == SourceState.ready) return _buildPage();
      final failed = state == SourceState.failed;
      return AvesScaffold(
        appBar: AppBar(title: Text(context.l10n.duplicateTitle)),
        body: _Message(icon: failed ? Icons.error_outline : Icons.photo_library_outlined, text: failed ? context.l10n.collectionLoadFailure : context.l10n.sourceStateLoading),
      );
    },
  );

  Widget _buildPage() {
    final showActions = !_scanning && _scanError == null && _result?.cancelled == false && _result!.groups.isNotEmpty;
    final selectedEntries = showActions ? _selectedEntries : const <AvesEntry>{};
    final selectedSize = showActions ? formatFileSize(settings.avesLocale, selectedEntries.fold(0, (sum, entry) => sum + (entry.sizeBytes ?? 0))) : '';
    return AvesScaffold(
      appBar: AppBar(
        title: Text(context.l10n.duplicateTitle),
        actions: [
          IconButton(tooltip: context.l10n.duplicateFilter, onPressed: _scanning || _submitting || _exporting ? null : () => _menu('filters'), icon: const Icon(Icons.filter_alt_outlined)),
          PopupMenuButton<String>(
            enabled: !_scanning && !_submitting && !_exporting,
            tooltip: context.l10n.duplicateOptions,
            onSelected: _menu,
            itemBuilder: (_) => [
              PopupMenuItem(value: 'history', child: Text(context.l10n.duplicateHistory)),
              if (_result?.cancelled == false) ...[PopupMenuItem(value: 'json', child: Text(context.l10n.duplicateExportJson)), PopupMenuItem(value: 'csv', child: Text(context.l10n.duplicateExportCsv))],
              if (showActions)
                for (final policy in DuplicateKeeper.values) PopupMenuItem(value: policy.name, child: Text(context.l10n.duplicatePolicy(policy.label(context.l10n)))),
            ],
          ),
        ],
      ),
      body: SafeArea(
        bottom: false,
        child: _buildBody(),
      ),
      bottomNavigationBar: !showActions
          ? null
          : DecoratedBox(
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                border: Border(top: BorderSide(color: Theme.of(context).colorScheme.outlineVariant)),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
                  child: Column(
                    mainAxisSize: .min,
                    crossAxisAlignment: .stretch,
                    children: [
                      Wrap(
                        alignment: .spaceBetween,
                        spacing: 12,
                        runSpacing: 4,
                        children: [
                          Text(context.l10n.duplicateSelected(selectedEntries.length), style: Theme.of(context).textTheme.bodySmall),
                          Text(selectedSize, style: Theme.of(context).textTheme.titleSmall),
                        ],
                      ),
                      const SizedBox(height: 10),
                      FilledButton.icon(
                        onPressed: _submitting || _exporting || selectedEntries.isEmpty ? null : _reviewAndDelete,
                        style: FilledButton.styleFrom(
                          minimumSize: const Size.fromHeight(48),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        icon: _submitting ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.delete_outline),
                        label: Text(context.l10n.duplicateReview(selectedEntries.length, selectedSize), maxLines: 2, overflow: .ellipsis),
                      ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }

  Widget _buildBody() {
    final controls = _ScanControls(
      mode: _mode,
      scope: _scope,
      scanning: _scanning,
      submitting: _submitting || _exporting,
      progress: _progress,
      onModeChanged: _changeMode,
      onScopeChanged: (scope) => setState(() {
        _generation++;
        _scope = scope;
        _result = null;
        _selection = null;
      }),
      onScan: _startScan,
      onCancel: _cancelScan,
    );
    Widget withControls(Widget content) => ListView(children: [controls, content]);
    if (_scanError case final error?) {
      return withControls(_Message(icon: Icons.error_outline, text: context.l10n.duplicateScanFailed(_errorMessage(error))));
    }
    if (_scanning) return withControls(_Message(icon: Icons.fact_check_outlined, text: _mode == DuplicateScanMode.exact ? context.l10n.duplicateScanningExact : context.l10n.duplicateScanningSimilar));
    final result = _result;
    if (result == null) {
      if (_fromHistory) return withControls(_Message(icon: Icons.filter_alt_outlined, text: context.l10n.duplicateConfirmScope));
      return withControls(
        _Message(
          icon: Icons.content_copy,
          text: _mode == DuplicateScanMode.exact ? context.l10n.duplicateExplainExact : context.l10n.duplicateExplainSimilar,
        ),
      );
    }
    if (result.cancelled) {
      return withControls(
        _Message(
          icon: Icons.cancel_outlined,
          text: context.l10n.duplicateCancelled,
        ),
      );
    }
    if (result.groups.isEmpty && result.issues.isEmpty) {
      return withControls(
        _Message(
          icon: Icons.check_circle_outline,
          text: _mode == DuplicateScanMode.exact ? context.l10n.duplicateNoExact : context.l10n.duplicateNoSimilar,
        ),
      );
    }
    final headers = <Widget>[
      controls,
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
        child: Column(
          crossAxisAlignment: .start,
          children: [
            Text(_mode == DuplicateScanMode.exact ? context.l10n.duplicateExactGroups(result.groups.length) : context.l10n.duplicateSimilarGroups(result.groups.length), style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(_mode == DuplicateScanMode.exact ? context.l10n.duplicateSelectExact : context.l10n.duplicateSelectSimilar),
          ],
        ),
      ),
      if (result.issues.isNotEmpty)
        Card(
          child: ExpansionTile(
            leading: const Icon(Icons.warning_amber),
            title: Text(context.l10n.duplicateIssueCount(result.issues.length)),
            children: [
              _reportRows(
                context,
                result.issues,
                (issue) => ListTile(
                  dense: true,
                  title: Text(_issueMessage(context.l10n, issue)),
                  subtitle: issue.uri.isEmpty ? null : Text(issue.uri),
                ),
              ),
            ],
          ),
        ),
    ];
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 20),
      itemCount: headers.length + result.groups.length,
      itemBuilder: (context, index) {
        if (index < headers.length) return headers[index];
        final group = result.groups[index - headers.length];
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: _DuplicateGroupCard(
            group: group,
            similar: _mode == DuplicateScanMode.similar,
            entries: _entriesFor(group),
            keeperId: _selection?.keepers[group.id],
            selectedIds: _selection?.selected[group.id] ?? const {},
            enabled: !_submitting && !group.fragment,
            onFrames: () => showDuplicateFrames(context, group, widget.service),
            onKeeperChanged: (id) => setState(() {
              _selection?.keep(group.id, id);
            }),
            onSelectionChanged: (id, selected) => setState(() {
              _selection?.select(group.id, id, selected);
            }),
          ),
        );
      },
    );
  }
}

class _ScanControls extends StatelessWidget {
  const new({
    required this.mode,
    required this.scope,
    required this.scanning,
    required this.submitting,
    required this.progress,
    required this.onModeChanged,
    required this.onScopeChanged,
    required this.onScan,
    required this.onCancel,
  });
  final DuplicateScanMode mode;
  final DuplicateScanScope scope;
  final bool scanning;
  final bool submitting;
  final DuplicateScanProgress? progress;
  final ValueChanged<DuplicateScanMode> onModeChanged;
  final ValueChanged<DuplicateScanScope> onScopeChanged;
  final VoidCallback onScan;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final p = progress;
    final stageLabel = switch (p?.stage) {
      'queued' => context.l10n.duplicateQueued,
      'similar-exact' => context.l10n.duplicateExcludeExact,
      'similar-clips' => context.l10n.duplicateSampling,
      'similar-grouping' => context.l10n.duplicateGrouping,
      'hashing' => context.l10n.duplicateReading,
      'verifying' => context.l10n.duplicateVerifying,
      'similar-fingerprinting' => context.l10n.duplicateFingerprinting,
      'similar-completed' => context.l10n.duplicateGrouped,
      'completed' => context.l10n.duplicateCompleted,
      _ => context.l10n.duplicatePreparing,
    };
    final busy = scanning || submitting;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(context.l10n.duplicateScope, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              Text(context.l10n.duplicateScopeDescription, style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 12),
              SegmentedButton<DuplicateScanMode>(
                segments: [
                  ButtonSegment(
                    value: DuplicateScanMode.exact,
                    label: Text(context.l10n.duplicateExact),
                    icon: const Icon(Icons.copy_outlined),
                  ),
                  ButtonSegment(
                    value: DuplicateScanMode.similar,
                    label: Text(context.l10n.duplicateSimilar),
                    icon: const Icon(Icons.auto_awesome_motion_outlined),
                  ),
                ],
                selected: {mode},
                showSelectedIcon: false,
                onSelectionChanged: busy ? null : (values) => onModeChanged(values.single),
              ),
              const SizedBox(height: 10),
              SegmentedButton<DuplicateScanScope>(
                segments: [
                  ButtonSegment(
                    value: DuplicateScanScope.all,
                    label: Text(context.l10n.duplicateAll),
                    icon: const Icon(Icons.perm_media_outlined),
                  ),
                  ButtonSegment(
                    value: DuplicateScanScope.photos,
                    label: Text(context.l10n.duplicatePhotos),
                    icon: const Icon(Icons.photo_outlined),
                  ),
                  ButtonSegment(
                    value: DuplicateScanScope.videos,
                    label: Text(context.l10n.drawerCollectionVideos),
                    icon: const Icon(Icons.videocam_outlined),
                  ),
                ],
                selected: {scope},
                showSelectedIcon: false,
                onSelectionChanged: busy ? null : (values) => onScopeChanged(values.single),
              ),
              const SizedBox(height: 10),
              if (scanning) ...[
                LinearProgressIndicator(
                  value: p == null || p.total == 0 ? null : p.processed / p.total,
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        p == null ? context.l10n.duplicatePreparingProgress : (p.total == 0 ? '$stageLabel  ${p.processed}' : '$stageLabel  ${p.processed}/${p.total}'),
                      ),
                    ),
                    TextButton(onPressed: onCancel, child: Text(context.l10n.cancelTooltip)),
                  ],
                ),
              ] else
                FilledButton.icon(
                  onPressed: submitting ? null : onScan,
                  icon: const Icon(Icons.search),
                  label: Text(context.l10n.duplicateStart),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// The outer list only virtualizes groups. Bound the viewport inside a large group or issue list too.
Widget _reportRows<T>(BuildContext context, List<T> items, Widget Function(T) buildRow) {
  if (items.length <= 8) return Column(children: items.map(buildRow).toList());
  return ConstrainedBox(
    constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .6),
    child: ListView.builder(
      primary: false,
      shrinkWrap: true,
      itemCount: items.length,
      itemBuilder: (context, index) => buildRow(items[index]),
    ),
  );
}

class _DuplicateGroupCard extends StatelessWidget {
  const new({
    required this.group,
    required this.similar,
    required this.onFrames,
    required this.entries,
    required this.keeperId,
    required this.selectedIds,
    required this.enabled,
    required this.onKeeperChanged,
    required this.onSelectionChanged,
  });
  final DuplicateGroup group;
  final bool similar;
  final VoidCallback onFrames;
  final List<AvesEntry> entries;
  final int? keeperId;
  final Set<int> selectedIds;
  final bool enabled;
  final ValueChanged<int> onKeeperChanged;
  final void Function(int id, bool selected) onSelectionChanged;

  @override
  Widget build(BuildContext context) {
    if (entries.length < 2) {
      return Card(
        child: ListTile(
          leading: const Icon(Icons.refresh),
          title: Text(context.l10n.duplicateGroupChanged),
          subtitle: Text(context.l10n.duplicateGroupInaccessible),
        ),
      );
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: .antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              context.l10n.duplicateGroupSize(similar ? (group.highConfidence ? context.l10n.duplicateHigh : context.l10n.duplicatePossible) : context.l10n.duplicateExact, entries.length),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text(
              similar ? _similarSummary(context, group) : context.l10n.duplicateFileSize(formatFileSize(settings.avesLocale, group.sizeBytes)),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            if (group.frames.values.any((frames) => frames.isNotEmpty)) TextButton.icon(onPressed: onFrames, icon: const Icon(Icons.movie_outlined), label: Text(context.l10n.duplicateCompareFrames)),
            RadioGroup<int>(
              groupValue: keeperId,
              onChanged: (id) {
                if (enabled && id != null) onKeeperChanged(id);
              },
              child: _reportRows(
                context,
                entries,
                (entry) => _DuplicateEntryTile(
                  entry: entry,
                  keeper: entry.id == keeperId,
                  selected: selectedIds.contains(entry.id),
                  enabled: enabled,
                  onSelected: (value) => onSelectionChanged(entry.id, value),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _similarSummary(BuildContext context, DuplicateGroup group) {
    if (group.fragment) return context.l10n.duplicateFragment;
    final score = group.similarityScore == null ? context.l10n.sectionUnknown : '${(group.similarityScore! * 100).round()}%';
    if (group.kind == 'video' && group.matchedFrames != null && group.totalFrames != null) {
      return context.l10n.duplicateVideoScore(score, group.matchedFrames!, group.totalFrames!);
    }
    return context.l10n.duplicateScore(score);
  }
}

class _DuplicateEntryTile extends StatelessWidget {
  const new({
    required this.entry,
    required this.keeper,
    required this.selected,
    required this.enabled,
    required this.onSelected,
  });
  final AvesEntry entry;
  final bool keeper;
  final bool selected;
  final bool enabled;
  final ValueChanged<bool> onSelected;

  @override
  Widget build(BuildContext context) {
    const extent = 64.0;
    return Material(
      color: keeper ? Theme.of(context).colorScheme.primaryContainer.withValues(alpha: .6) : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: .antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: ThumbnailImage(
                entry: entry,
                extent: extent,
                devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.fileNameWithoutExtension != null ? '${entry.fileNameWithoutExtension}${entry.extension ?? ''}' : (entry.sourceTitle ?? entry.uri),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    entry.path ?? entry.uri,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  RadioListTile<int>(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: entry.id,
                    enabled: enabled,
                    title: Text(context.l10n.duplicateKeepCopy, semanticsLabel: context.l10n.duplicateKeep(entry.bestTitle ?? entry.uri)),
                  ),
                ],
              ),
            ),
            Checkbox(
              semanticLabel: context.l10n.duplicateRemove(entry.bestTitle ?? entry.uri),
              value: keeper ? false : selected,
              onChanged: keeper || !enabled ? null : (value) => onSelected(value ?? false),
            ),
          ],
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const new({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 48),
          const SizedBox(height: 12),
          Text(text, textAlign: TextAlign.center),
        ],
      ),
    ),
  );
}
