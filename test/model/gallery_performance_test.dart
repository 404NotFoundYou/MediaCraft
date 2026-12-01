import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/filters/covered/location.dart';
import 'package:aves/model/metadata/address.dart';
import 'package:aves/model/source/media_store_source.dart';
import 'package:flutter_test/flutter_test.dart';

import '../common.dart';
import '../fake/media_store_service.dart';

class _CountingSource extends MediaStoreSource {
  int snapshots = 0, dateLists = 0;

  @override
  Set<AvesEntry> get allEntries {
    snapshots++;
    return super.allEntries;
  }

  @override
  List<AvesEntry> get sortedEntriesByDate {
    dateLists++;
    return super.sortedEntriesByDate;
  }
}

void main() {
  setUpAll(setUpAllServices);
  setUp(setUpServices);
  tearDownAll(tearDownAllServices);
  const album = '/storage/emulated/0/DCIM/Camera';
  const target = '/storage/emulated/0/Pictures/Copy';
  AvesEntry image(int i) => FakeMediaStoreService.newImage(album, 'image$i', id: 1000000 + i);

  test('batch copy finds replacements once, keeps trashed items and returns originals for notifications', () async {
    final source = _CountingSource();
    addTearDown(source.dispose);
    await source.loadDates();
    final entries = List.generate(20000, image);
    final old = FakeMediaStoreService.newImage(target, 'image0', id: 2000099);
    final trash = FakeMediaStoreService.newImage(target, 'image0', id: 2000098)..trashed = true;
    source.addEntries({trash, old, ...entries}, notify: false);
    final selected = entries.take(200).toSet();
    final moved = await source.updateAfterMove(todoEntries: selected, moveType: .copy, destinationAlbums: {target}, movedOps: selected.map((entry) => FakeMediaStoreService.moveOpEventForMove(entry, album, target)).toSet());
    expect(moved, selected);
    expect(old.isDisposed, isTrue);
    expect(trash.isDisposed, isFalse);
    expect(source.snapshots, lessThanOrEqualTo(2));
    expect(source.visibleEntries.where((e) => e.directory == target).length, 200);
  });

  test('place counts, bytes and cover share one pass over visible media and refresh after an address change', () async {
    final source = _CountingSource();
    addTearDown(source.dispose);
    await source.loadDates();
    final entries = List.generate(20000, (i) => image(i)..addressDetails = AddressDetails(id: 1000000 + i, locality: 'city${i % 200}'));
    entries.last.trashed = true;
    source.addEntries(entries.toSet(), notify: false);
    final filters = source.sortedPlaces.map((s) => LocationFilter(LocationLevel.place, s)).toList();
    for (final filter in filters) {
      final count = filter.place == 'city199' ? 99 : 100;
      expect(source.count(filter), count);
      expect(source.size(filter), count * 42);
      expect(source.recentEntry(filter)?.addressDetails?.place, filter.place);
    }
    expect(source.dateLists, 1);
    final city = LocationFilter(LocationLevel.place, 'city0');
    expect(source.count(city.reverse()), 19999 - 100);
    expect(source.count(LocationFilter.unlocated), 19999);
    expect(source.count(LocationFilter.located), 0);
    entries.first.addressDetails = AddressDetails(id: entries.first.id, locality: 'another');
    source.onAddressMetadataChanged();
    expect(source.count(city), 99);
    expect(source.recentEntry(LocationFilter(LocationLevel.place, 'another')), same(entries.first));
  });
}
