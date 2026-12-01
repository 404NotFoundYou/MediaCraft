import 'package:aves/model/source/section_keys.dart';
import 'package:aves/widgets/common/grid/sections/layout/fixed_extent_section_layout.dart';
import 'package:aves/widgets/common/grid/sections/layout/fixed_extent_sectioned_list_layout.dart';
import 'package:aves/widgets/common/grid/sections/list_layout.dart';
import 'package:aves/widgets/common/grid/sections/section_layout.dart';
import 'package:aves/widgets/common/grid/sliver.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _Section extends FixedExtentSectionLayout {
  static int reads = 0;
  new(int i) : super(sectionKey: const SectionKey(), firstIndex: 2 * i, lastIndex: 2 * i + 1, minOffset: 80.0 * i, maxOffset: 80.0 * (i + 1), headerExtent: 32, tileHeight: 48, spacing: 0, builder: (_, _) => const SizedBox());
  @override
  int get lastIndex {
    reads++;
    return super.lastIndex;
  }

  @override
  double get maxOffset {
    reads++;
    return super.maxOffset;
  }
}

void main() {
  test('layout and hit testing preserve their different shared-edge rules', () {
    final sections = [_Section(0), _Section(1), _Section(3)];
    expect(sections.atChildIndex(-1), isNull);
    expect(sections.atChildIndex(1), same(sections.first));
    expect(sections.atChildIndex(2), same(sections[1]));
    expect(sections.atChildIndex(4), isNull);
    expect(sections.atScrollOffset(80), same(sections.first));
    expect(sections.atScrollOffset(80, includeEnd: false), same(sections[1]));
    expect(sections.atScrollOffset(210), isNull);
    expect(sections.atScrollOffset(320, includeEnd: false), isNull);
    expect(<SectionLayout>[].atScrollOffset(0), isNull);
  });

  testWidgets('a 48-pixel scroll near the end of 2000 day sections does bounded layout work', (tester) async {
    final controller = ScrollController();
    final layout = FixedExtentSectionedListLayout<int>(sections: const {}, showHeaders: true, spacing: 0, horizontalPadding: 0, columnCount: 1, tileWidth: 80, tileHeight: 48, sectionLayouts: List.generate(2000, _Section.new));
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Provider<SectionedListLayout<int>>.value(
          value: layout,
          child: CustomScrollView(controller: controller, scrollCacheExtent: const ScrollCacheExtent.pixels(0), slivers: const [SectionedListSliver<int>()]),
        ),
      ),
    );
    controller.jumpTo(1900 * 80);
    await tester.pump();
    _Section.reads = 0;
    controller.jumpTo(1900 * 80 + 48);
    await tester.pump();
    expect(_Section.reads, inInclusiveRange(1, 1500));
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });
}
