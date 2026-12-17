/// Rhythm from the page's columns, for a staff whose read lengths do not add up to the measure.
///
/// Notes that sound together are printed at one x on every staff of a system, and later notes stand further right. The
/// staves that do add up say which tick each x is, so a staff with one misread length has its other onsets fixed by them.
library;

import 'dart:math' as math;

import 'notation.dart';

/// One staff's reading of a measure with its notehead columns from left to right, in staff spaces of the system.
typedef StaffColumns = ({List<Ev> events, List<double> columns});

/// The x, tick and shortest length of every onset of a staff whose lengths fill [length] and pair up with its columns;
/// else null.
List<(double, int, int)>? columnTicks(StaffColumns s, int length) {
  final (notes, total, groups) = eventsToNotes(s.events);
  final struck = [
    for (final (start, ns) in groups)
      if (ns.isNotEmpty) (start, ns.map((n) => n.duration).reduce(math.min)),
  ];
  if (total != length || notes.isEmpty || struck.length != s.columns.length) return null;
  return [for (final (i, (start, shortest)) in struck.indexed) (s.columns[i], start, shortest)];
}

/// Whether [staff]'s lengths fill [length] and put every onset where the columns of the [others] allow it.
bool agreesWithColumns(StaffColumns staff, int length, List<List<(double, int, int)>> others) {
  final own = columnTicks(staff, length);
  if (own == null) return false;
  final known = [for (final o in others) ...o];
  return own.every((o) => _misfit(known, o.$1, o.$2) != null);
}

/// The onset ticks of the sounding groups, and the summed length.
(List<int>, int) _starts(List<Ev> events) {
  final (notes, total, groups) = eventsToNotes(events);
  if (notes.isEmpty) return (const [], total);
  return (
    [
      for (final (start, ns) in groups)
        if (ns.isNotEmpty) start,
    ],
    total,
  );
}

/// [staff]'s notes at the ticks the columns of the other staves ([others], each from [columnTicks]) allow. Null when
/// the columns do not pair up with the onsets or do not settle them. [hollow] tells whether the note of a column has a
/// hollow head, for a note read as a half or longer that the next one now starts under.
(List<NoteOut>, List<NoteGroup>)? rhythmFromColumns(
  StaffColumns staff,
  int length,
  List<List<(double, int, int)>> others, {
  bool Function(int column, NoteOut note)? hollow,
}) {
  final (own, total) = _starts(staff.events);
  if (own.isEmpty || own.length != staff.columns.length || total == length || others.every((o) => o.isEmpty)) {
    return null;
  }
  final known = [for (final o in others) ...o];
  return _asTriplet(staff, length, total, known) ?? _onGrid(staff, length, own, total, known, hollow);
}

/// What placing column [x] at tick [t] contradicts: null when the page rules it out.
double? _misfit(List<(double, int, int)> known, double x, int t) {
  var near = 0.0;
  for (final (kx, kt, _) in known) {
    final d = kx - x;
    if (d.abs() <= 0.45) {
      if (kt != t) return null;
    } else if (d < 0) {
      if (kt > t || (kt == t && d < -1.3)) return null;
      if (kt == t) near = 0.4;
    } else {
      if (kt < t || (kt == t && d > 1.3)) return null;
      if (kt == t) near = 0.4;
    }
  }
  return near;
}

/// Three equal notes in a row read as plain values that overrun the measure by exactly one of them are a triplet, when
/// every column then stands where the other staves have it (넉넉히 m097: quarters under a 3 that was not read).
(List<NoteOut>, List<NoteGroup>)? _asTriplet(
  StaffColumns staff,
  int length,
  int total,
  List<(double, int, int)> known,
) {
  final events = staff.events, d = total - length;
  if (d < 120 || d % 120 != 0) return null;
  final heads = [
    for (var i = 0; i < events.length; i++)
      if (!events[i].isChord && (i == 0 || !events[i - 1].isChord)) i,
  ];
  List<Ev> chord(int g) => [
    for (final e in events.sublist(heads[g], g + 1 < heads.length ? heads[g + 1] : events.length))
      if (!e.isChord) e,
  ];
  final plain = [for (var g = 0; g < heads.length; g++) chord(g).every((e) => e.pitch != null && e.dur == d)];
  (List<NoteOut>, List<NoteGroup>)? found;
  for (var g = 0; g + 2 < heads.length; g++) {
    if (!plain[g] || !plain[g + 1] || !plain[g + 2]) continue;
    // Three of a longer run could be any three.
    if (g > 0 && plain[g - 1] || g + 3 < heads.length && plain[g + 3]) continue;
    final end = g + 3 < heads.length ? heads[g + 3] : events.length;
    final tried = [
      for (final (i, e) in events.indexed) i >= heads[g] && i < end && !e.isChord ? e.withDur(d * 2 ~/ 3) : e,
    ];
    final (starts, _) = _starts(tried);
    if ([for (final (i, t) in starts.indexed) _misfit(known, staff.columns[i], t)].contains(null)) continue;
    if (found != null) return null;
    final (notes, _, groups) = eventsToNotes(tried);
    found = (notes, groups);
  }
  return found;
}

/// The onsets moved to grid ticks the columns allow, keeping as many of the staff's own lengths as possible; null when
/// more than one answer is equally good. A reading whose overflow [eventsToNotes] already laid under a held note as the
/// columns have it comes back as it is.
(List<NoteOut>, List<NoteGroup>)? _onGrid(
  StaffColumns staff,
  int length,
  List<int> own,
  int total,
  List<(double, int, int)> known,
  bool Function(int column, NoteOut note)? hollow,
) {
  final n = own.length;
  final grid = {
    for (var t = 0; t < length; t += 120) t,
    for (final (_, t, _) in known) t,
    for (final t in own)
      if (t < length) t,
  }.toList()..sort();

  // Per tick of the last placed onset: the least cost and how many ways reach it.
  var best = <int, (double, int, List<int>)>{};
  for (var i = 0; i < n; i++) {
    final next = <int, (double, int, List<int>)>{};
    for (final t in grid) {
      final here = _misfit(known, staff.columns[i], t);
      if (here == null) continue;
      void offer(double cost, int ways, List<int> path) {
        final old = next[t];
        if (old == null || cost < old.$1 - 1e-6) {
          next[t] = (cost, ways, path);
        } else if ((cost - old.$1).abs() <= 1e-6) {
          next[t] = (old.$1, old.$2 + ways, old.$3);
        }
      }

      if (i == 0) {
        offer(here + (t == own[0] ? 0 : 1), 1, [t]);
        continue;
      }
      best.forEach((s, b) {
        if (s < t) offer(b.$1 + here + (t - s == own[i] - own[i - 1] ? 0 : 1), b.$2, [...b.$3, t]);
      });
    }
    best = next;
    if (best.isEmpty) return null;
  }
  final ends = [
    for (final e in best.entries) (e.value.$1 + (length - e.key == total - own.last ? 0 : 1), e.value.$2, e.value.$3),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  final (cost, ways, ticks) = ends.first;
  if (ways > 1 || ends.length > 1 && ends[1].$1 - cost < 0.2 || cost > math.max(2, n / 2) + 0.9) return null;
  final (notes, _, groups) = eventsToNotes(staff.events, length, true);
  final settled = [
    for (final (start, ns) in groups)
      if (ns.isNotEmpty) start,
  ];
  final (placed, placedGroups, shortened) = _placed(staff.events, length, own, total, ticks, known, hollow);
  final stands = [for (var i = 0; i < n; i++) settled[i] == ticks[i]].every((same) => same);
  // Onsets that stand while time is missing confirm nothing: the misread length is the last one, or a rest's.
  if (stands && total < length) return null;
  return stands && !shortened ? (notes, groups) : (placed, placedGroups);
}

(List<NoteOut>, List<NoteGroup>, bool) _placed(
  List<Ev> events,
  int length,
  List<int> own,
  int total,
  List<int> ticks,
  List<(double, int, int)> known,
  bool Function(int column, NoteOut note)? hollow,
) {
  final (notes, _, groups) = eventsToNotes(events);
  final out = <NoteGroup>[];
  var i = 0, shortened = false;
  for (final (_, ns) in groups) {
    if (ns.isEmpty) {
      out.add((out.isEmpty ? 0 : out.last.$1, const [])); // a rest parts the notes around it
      continue;
    }
    final gap = (i + 1 < ticks.length ? ticks[i + 1] : length) - ticks[i];
    for (final note in ns) {
      note.start = ticks[i];
      // The length that moved time on was misread, unless it is a half note or longer, held under the other voice's
      // notes.
      final moved = (i + 1 < own.length ? own[i + 1] : total) - own[i];
      if (note.duration > gap && note.duration <= moved && (note.duration < 960 || !(hollow?.call(i, note) ?? true))) {
        shortened |= note.duration >= 960;
        note.duration = gap;
      } else if (note.duration == moved && note.duration < gap) {
        // Either the note was misread or a rest after it was not read (or is left out on the page). A 16th more likely
        // lost a flag too many; else what the other staves strike with it tells. A filled head is no half note.
        final lengths = [
          for (final (_, tick, d) in known)
            if (tick == ticks[i]) d,
        ];
        int count(int d) => lengths.where((l) => l == d).length;
        final slip = note.duration == 120 && gap == 240;
        final held = gap < 960 || note.duration >= 960 || (hollow?.call(i, note) ?? true);
        if (held && (slip || count(gap) > count(note.duration))) note.duration = gap;
      }
      note.duration = math.min(note.duration, length - note.start);
    }
    out.add((ticks[i], ns));
    i++;
  }
  return (notes, out, shortened);
}
