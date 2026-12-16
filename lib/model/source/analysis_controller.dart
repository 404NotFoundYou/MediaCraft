import 'dart:math';

import 'package:aves/services/common/service_policy.dart';
import 'package:flutter/foundation.dart';
import 'package:leak_tracker/leak_tracker.dart';

class AnalysisController {
  final bool canStartService, force;
  final int progressTotal, progressOffset;
  final List<int>? entryIds;

  final ValueNotifier<bool> _stopSignal = ValueNotifier(false);

  new({
    this.canStartService = true,
    this.entryIds,
    this.force = false,
    this.progressTotal = 0,
    this.progressOffset = 0,
  }) {
    if (kFlutterMemoryAllocationsEnabled) {
      LeakTracking.dispatchObjectCreated(
        library: 'aves',
        className: '$AnalysisController',
        object: this,
      );
    }
  }

  void dispose() {
    if (kFlutterMemoryAllocationsEnabled) {
      LeakTracking.dispatchObjectDisposed(object: this);
    }
    _stopSignal.dispose();
  }

  bool get isStopping => _stopSignal.value;

  void enableStopSignal() => _stopSignal.value = true;

  Future<void> processEntries<T>(Iterable<T> entries, Future<void> Function(T) process) async {
    final iterator = entries.iterator;
    Future<void> worker() async {
      while (!isStopping && iterator.moveNext()) {
        final entry = iterator.current;
        await scanServicePolicy.call(() async {
          // Another analysis can occupy the queue while this entry is waiting.
          if (!isStopping) await process(entry);
        });
      }
    }

    await Future.wait(List.generate(min(entries.length, scanServicePolicy.concurrentTaskMax), (_) => worker()));
  }
}
