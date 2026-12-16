/// Onsets checked against where the notes stand: an engraver puts notes sounding together at one
/// x across a system's staves, so a staff whose notes sit at the x of other staves' later (or
/// earlier) beats lost a rest, or read a note too long, before them.
library;

import 'dart:math' as math;

import 'parts.dart';

/// One suspected run of a staff's notes at the wrong onset: from [from] on, its notes stand where
/// the other staves sound [delta] ticks later.
class OnsetShift {
  final int measure, staff, from, delta, notes;

  /// The run stops before this onset, whose notes the other staves confirm in place; null: to the end.
  final int? until;
  const OnsetShift(this.measure, this.staff, this.from, this.delta, this.notes, [this.until]);
  @override
  String toString() =>
      'm${measure + 1} staff $staff from $from delta $delta ($notes notes)${until == null ? '' : ' until $until'}';
}

/// x of each onset of [staff] in [m], when the reader's notehead columns and the onsets pair up one
/// to one (otherwise null: no claim is made from a staff whose heads do not line up).
Map<int, double>? _columns(MeasureRecord m, int staff) {
  final local = m.staves.indexOf(staff);
  if (local < 0) return null;
  final heads = m.headColumns[local];
  if (heads == null || heads.isEmpty) return null;
  final ticks = {
    for (final n in m.notes)
      if (n.staff == staff) n.start,
  }.toList()..sort();
  if (ticks.length != heads.length) return null;
  return {for (var i = 0; i < ticks.length; i++) ticks[i]: heads[i]};
}

/// Runs of notes that the other staves' columns place [delta] ticks off, per measure and staff.
List<OnsetShift> onsetShifts(List<MeasureRecord> written) {
  final out = <OnsetShift>[];
  for (final (mi, m) in written.indexed) {
    final spans = m.staffSpans;
    if (spans == null || spans.isEmpty) continue;
    final sp = npMedianOf([for (final s in spans) (s[1] - s[0]) / 4]);
    if (sp <= 0) continue;
    final columns = <int, Map<int, double>>{};
    for (final staff in m.staves) {
      final c = _columns(m, staff);
      if (c != null) columns[staff] = c;
    }
    for (final staff in m.staves) {
      final own = columns[staff];
      if (own == null) continue;
      final found = out.length;
      if (own.length >= 2) _oldRun(mi, m, staff, own, columns, sp, out);
      if (out.length == found) _gapRun(mi, m, staff, own, columns, sp, out);
    }
  }
  return out;
}

/// The suffix of [staff]'s onsets whose every placed onset agrees on one nonzero delta, with two
/// placed at least.
void _oldRun(
  int mi,
  MeasureRecord m,
  int staff,
  Map<int, double> own,
  Map<int, Map<int, double>> columns,
  double sp,
  List<OnsetShift> out,
) {
  // Where the other staves sound each tick: x per tick, kept only where they agree.
  final reference = <int, List<double>>{};
  for (final MapEntry(key: other, value: c) in columns.entries) {
    if (other == staff) continue;
    c.forEach((t, x) => reference.putIfAbsent(t, () => []).add(x));
  }
  // A beat counts when two other staves sound it at one x (or the only other staff does): one
  // staff that is itself off cannot move the rest.
  final sources = math.min(2, columns.length - 1);
  final refX = {
    for (final MapEntry(key: t, value: xs) in reference.entries)
      if (xs.length >= sources && xs.reduce(math.max) - xs.reduce(math.min) < 0.8 * sp)
        t: xs.reduce((a, b) => a + b) / xs.length,
  };
  if (refX.length < 2) return;
  // Each own onset's tick as the other staves would read its x: the reference tick within half a
  // staff space, if exactly one.
  final implied = <int, int?>{};
  own.forEach((t, x) {
    final near = [
      for (final MapEntry(key: rt, value: rx) in refX.entries)
        if ((rx - x).abs() < 0.5 * sp) rt,
    ];
    implied[t] = near.length == 1 ? near.single : null;
  });
  final ticks = own.keys.toList()..sort();
  // A suffix whose every placed onset agrees on one nonzero delta, and that has at least two.
  for (var i = 0; i < ticks.length; i++) {
    final deltas = <int>{};
    var placed = 0;
    for (var j = i; j < ticks.length; j++) {
      final r = implied[ticks[j]];
      if (r == null) continue;
      deltas.add(r - ticks[j]);
      placed++;
    }
    if (placed >= 2 && deltas.length == 1 && deltas.single != 0) {
      // Before the run, onsets the other staves confirm where they are.
      final before = [
        for (var j = 0; j < i; j++)
          if (implied[ticks[j]] != null) implied[ticks[j]]! - ticks[j],
      ];
      if (before.every((d) => d == 0)) out.add(OnsetShift(mi, staff, ticks[i], deltas.single, placed));
      break;
    }
    if (implied[ticks[i]] != null && implied[ticks[i]] != ticks[i]) break;
  }
}

/// A staff whose first reading falls [gap] short of the measure (a rest the reader dropped): the run of its
/// notes from the first one standing at a later onset of the other staves moves [gap] later, when
/// at least one of them stands exactly there and none contradicts it. The run ends at the end of the
/// measure or at the first onset the other staves confirm in place.
void _gapRun(
  int mi,
  MeasureRecord m,
  int staff,
  Map<int, double> own,
  Map<int, Map<int, double>> columns,
  double sp,
  List<OnsetShift> out,
) {
  final total = m.staffTotals[m.staves.indexOf(staff)];
  if (total == null || total <= 0 || total >= m.length) return;
  final gap = m.length - total;
  // Where the other staves sound each tick: the x most of them agree on (two at least, or the only
  // other staff), so one staff that is itself off neither moves nor blocks the rest.
  final reference = <int, List<double>>{};
  for (final MapEntry(key: other, value: c) in columns.entries) {
    if (other == staff) continue;
    c.forEach((t, x) => reference.putIfAbsent(t, () => []).add(x));
  }
  final sources = math.min(2, columns.length - 1);
  final refX = <int, double>{};
  reference.forEach((t, xs) {
    List<double> best = const [];
    for (final x in xs) {
      final near = [
        for (final y in xs)
          if ((y - x).abs() < 0.8 * sp) y,
      ];
      if (near.length > best.length) best = near;
    }
    if (best.length >= sources &&
        2 * best.length > xs.length &&
        best.reduce(math.max) - best.reduce(math.min) < 0.8 * sp) {
      refX[t] = best.reduce((a, b) => a + b) / best.length;
    }
  });
  if (refX.length < 2) return;
  int? implied(int t) {
    final near = [
      for (final MapEntry(key: rt, value: rx) in refX.entries)
        if ((rx - own[t]!).abs() < 0.5 * sp) rt,
    ];
    return near.length == 1 ? near.single : null;
  }

  bool late(int t) => refX.entries.any((e) => e.key > t && own[t]! > e.value + 0.5 * sp);
  bool fits(int t) => refX.entries.every(
    (e) => !((e.key < t + gap && e.value > own[t]! + 0.5 * sp) || (e.key > t + gap && e.value < own[t]! - 0.5 * sp)),
  );
  final ticks = own.keys.toList()..sort();
  final i = ticks.indexWhere((t) {
    final r = implied(t);
    return r == null ? late(t) : r != t;
  });
  if (i < 0) return;
  final first = implied(ticks[i]);
  if (first != null && first - ticks[i] != gap) return;
  var j = i, placed = 0;
  for (; j < ticks.length; j++) {
    final r = implied(ticks[j]);
    if (r == ticks[j]) break;
    if (r == null) {
      if (!fits(ticks[j])) return;
    } else {
      if (r - ticks[j] != gap) return;
      placed++;
    }
  }
  if (placed < 1) return;
  if (j < ticks.length) {
    for (final t in ticks.skip(j)) {
      final r = implied(t);
      if (r != null && r != t) return;
    }
    if (ticks[j - 1] + gap >= ticks[j]) return;
  }
  out.add(OnsetShift(mi, staff, ticks[i], gap, placed, j < ticks.length ? ticks[j] : null));
}

double npMedianOf(List<double> v) {
  if (v.isEmpty) return 0;
  final s = [...v]..sort();
  return s.length.isOdd ? s[s.length ~/ 2] : (s[s.length ~/ 2 - 1] + s[s.length ~/ 2]) / 2;
}

/// Moves each run [onsetShifts] found to where its notes stand. Notes pushed past the measure's
/// end were read where a rest stood: they are dropped, and one reaching over the barline ends there.
void applyOnsetShifts(List<MeasureRecord> written, List<OnsetShift> shifts) {
  for (final s in shifts) {
    final m = written[s.measure];
    final length = s.until ?? m.length;
    final moved = [
      for (final n in m.notes)
        if (n.staff == s.staff && n.start >= s.from && n.start < length) n,
    ];
    // A shift earlier must not run into the notes before the run.
    final before = m.notes.where((n) => n.staff == s.staff && n.start < s.from);
    if (s.delta < 0 && before.any((n) => n.start + n.duration > s.from + s.delta)) continue;
    for (final n in moved) {
      n.start += s.delta;
    }
    m.notes.removeWhere((n) => moved.contains(n) && n.start >= length);
    for (final n in moved) {
      if (n.start + n.duration > length) n.duration = length - n.start;
    }
  }
}
