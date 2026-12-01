import 'package:aves/model/source/section_keys.dart';
import 'package:equatable/equatable.dart';
import 'package:material_ui/material_ui.dart';

@immutable
abstract class const SectionLayout({
  required final SectionKey sectionKey,
  required final int firstIndex,
  required final int lastIndex,
  required final double minOffset,
  required final double maxOffset,
  required final double headerExtent,
  required final double spacing,
  required final IndexedWidgetBuilder builder,
}) extends Equatable {
  final int bodyFirstIndex = firstIndex + 1;
  final double bodyMinOffset = minOffset + headerExtent;

  @override
  List<Object?> get props => [sectionKey, firstIndex, lastIndex, minOffset, maxOffset, headerExtent, spacing];

  bool hasChild(int index) => firstIndex <= index && index <= lastIndex;

  bool hasChildAtOffset(double scrollOffset) => minOffset <= scrollOffset && scrollOffset <= maxOffset;

  double indexToLayoutOffset(int index);

  double indexToMainAxisExtent(int index);

  int getMinChildIndexForScrollOffset(double scrollOffset);

  int getMaxChildIndexForScrollOffset(double scrollOffset);
}

extension SectionLookup on List<SectionLayout> {
  SectionLayout? _firstEndingWhere(bool Function(SectionLayout) test) {
    var low = 0, high = length;
    while (low < high) {
      final mid = low + ((high - low) ~/ 2);
      if (test(this[mid])) {
        high = mid;
      } else {
        low = mid + 1;
      }
    }
    return low < length ? this[low] : null;
  }

  SectionLayout? atChildIndex(int index) {
    final section = _firstEndingWhere((s) => index <= s.lastIndex);
    return section != null && section.hasChild(index) ? section : null;
  }

  SectionLayout? atScrollOffset(double offset, {bool includeEnd = true}) {
    // Hit testing uses the next section at a shared edge. Layout uses the preceding one.
    if (!includeEnd) return _firstEndingWhere((s) => offset < s.maxOffset);
    final section = _firstEndingWhere((s) => offset <= s.maxOffset);
    return section != null && section.hasChildAtOffset(offset) ? section : null;
  }
}
