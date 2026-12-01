import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/filters/covered/location.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/model/source/filter_summary.dart';

mixin PlaceMixin on SourceBase {
  // by place
  Map<String, FilterSummary>? _filterSummary;

  void invalidatePlaceFilterSummary({
    Set<AvesEntry>? entries,
    Set<String>? places,
    bool notify = true,
  }) {
    if (_filterSummary == null) return;
    _filterSummary = null;
    if (entries != null) {
      places = {...?places, ...entries.map((entry) => entry.addressDetails?.place).nonNulls};
    }
    if (notify) {
      eventBus.fire(PlaceSummaryInvalidatedEvent(places));
    }
  }

  FilterSummary _getSummary(LocationFilter filter) {
    // Empty-place filters use GPS, and reversed filters can match entries in other places.
    if (filter.place.isEmpty || filter.reversed) return computeFilterSummary(filter);
    final summaries = _filterSummary ??= _computePlaceSummaries();
    return summaries[filter.place] ?? FilterSummary.empty;
  }

  Map<String, FilterSummary> _computePlaceSummaries() {
    final counts = <String, int>{};
    final sizes = <String, int>{};
    final recent = <String, AvesEntry>{};
    for (final entry in sortedEntriesByDate) {
      final place = entry.addressDetails?.place;
      if (place == null || place.isEmpty) continue;
      counts[place] = (counts[place] ?? 0) + 1;
      sizes[place] = (sizes[place] ?? 0) + (entry.sizeBytes ?? 0);
      recent.putIfAbsent(place, () => entry);
    }
    return {for (final place in counts.keys) place: FilterSummary(entryCount: counts[place]!, size: sizes[place]!, recentEntry: recent[place])};
  }

  int placeEntryCount(LocationFilter filter) => _getSummary(filter).entryCount;

  int placeSize(LocationFilter filter) => _getSummary(filter).size;

  AvesEntry? placeRecentEntry(LocationFilter filter) => _getSummary(filter).recentEntry;
}

class PlacesChangedEvent;

class const PlaceSummaryInvalidatedEvent(final Set<String>? places);
