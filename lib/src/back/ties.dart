/// Image evidence for ties, independent of part naming and sounding octave shifts.
library;

import 'dart:math' as math;

import '../types.dart';
import 'notation.dart';
import 'page_layout.dart';

class TieMeasure {
  final int index;
  final double left, right;
  final String clef;
  final int line;
  final List<List<NoteOut>> groups;
  const TieMeasure(this.index, this.left, this.right, this.clef, this.line, this.groups);
}

class TieCheck {
  final Map<NoteOut, bool> decisions;
  final Map<int, String> unmapped;
  final List<TieProbe> probes;

  /// Candidates [checkStaffTies] rejects even while the experimental image-tie decisions are off.
  final Set<NoteOut> empty;

  /// Ties plainly drawn between two notes of one pitch that the reader did not propose.
  final Set<NoteOut> drawn;
  const TieCheck(this.decisions, this.unmapped, [this.probes = const [], this.empty = const {}, this.drawn = const {}]);
}

/// New ties remain disabled until independently calibrated on judged scans.
const addImageTies = false;

class TieProbe {
  final int measure;
  final NoteOut note;
  final bool candidate, decision, arcPresent, clean;
  final String reason;
  final double gap, coverage, observable, longestMiss;
  final double left, right, yA, yB, unit;
  final Set<String> masks;
  final List<(int, double)> path;
  final List<(int, int, String)> maskPixels;
  const TieProbe({
    required this.measure,
    required this.note,
    required this.candidate,
    required this.decision,
    required this.arcPresent,
    required this.clean,
    required this.reason,
    required this.gap,
    required this.coverage,
    required this.observable,
    required this.longestMiss,
    required this.left,
    required this.right,
    required this.yA,
    required this.yB,
    required this.unit,
    required this.masks,
    required this.path,
    required this.maskPixels,
  });
}

class _Group {
  final List<NoteOut> notes;
  final double left, right;
  final String clef;
  final int line, measure;

  /// Every head of the measure was found, so each note's own tie can be judged.
  final bool exact;
  const _Group(this.notes, this.left, this.right, this.clef, this.line, this.measure, this.exact);
  double get x => (left + right) / 2;
}

/// Returns decisions without mutating notes or pixels. Empty groups are rests and break adjacency.
/// Call once per system staff, after the legacy rules have proposed all candidate ties.
TieCheck checkStaffTies(Binary binary, ScanStaff staff, List<TieMeasure> measures, {bool diagnostics = false}) {
  final probes = <TieProbe>[];
  final mask = _LineMask(binary, staff);
  final decisions = <NoteOut, bool>{};
  final emptyNotes = <NoteOut>{}, drawn = <NoteOut>{};
  final unmapped = <int, String>{};
  _Group? previous;
  for (final measure in measures) {
    final heads = staff.noteHeads.where((h) => h.$1 >= measure.left && h.$1 < measure.right).toList()
      ..sort((a, b) => a.$1.compareTo(b.$1));
    final clusters = <List<(double, double)>>[];
    final unit = staff.averageUnitSize;
    for (final head in heads) {
      if (clusters.isEmpty || head.$1 - clusters.last.first.$1 > 1.1 * unit) {
        clusters.add([head]);
      } else {
        clusters.last.add(head);
      }
    }
    final sounding = measure.groups.where((g) => g.isNotEmpty).toList();
    String? reason;
    if (clusters.length != sounding.length) {
      reason = '${sounding.length} groups, ${clusters.length} head clusters';
    } else if (sounding.expand((g) => g).any((n) => n.writtenStep == null)) {
      reason = 'missing written pitch';
    } else if (!{'G', 'F', 'C'}.contains(measure.clef)) {
      reason = 'unsupported clef';
    }
    if (reason != null) {
      unmapped[measure.index] = reason;
      previous = null;
      continue;
    }
    // A chord missing a head (merged or displaced) still stands where its column stands: enough to see a slur.
    final exact = List.generate(sounding.length, (i) => i).every((i) => sounding[i].length == clusters[i].length);
    if (!exact) unmapped[measure.index] = 'head count differs within a chord';
    if (measure.groups.isEmpty) previous = null;
    final earlier = <_Group>[];
    var i = 0;
    for (final notes in measure.groups) {
      if (notes.isEmpty) {
        previous = null;
        continue;
      }
      final cluster = clusters[i++];
      final group = _Group(
        notes,
        cluster.map((h) => h.$1 - h.$2 / 2).reduce(math.min),
        cluster.map((h) => h.$1 + h.$2 / 2).reduce(math.max),
        measure.clef,
        measure.line,
        measure.index,
        exact,
      );
      final before = previous;
      // One voice's held note meets its partner past the other voice's notes (쉼 m005: a half tied over an eighth).
      if (exact) {
        for (final from in earlier) {
          if (identical(from, before)) continue;
          for (final note in from.notes) {
            if (note.tie || note.start + note.duration != notes.first.start) continue;
            final partners = notes.where((n) => n.pitch == note.pitch).toList();
            if (partners.length != 1) continue;
            if (_tieDrawn(staff, mask, from, group, _headY(staff, from, note), _headY(staff, group, partners.single))) {
              drawn.add(note);
            }
          }
        }
      }
      earlier.add(group);
      if (before != null) {
        final checked = <(NoteOut, double, double, _Evidence)>[];
        for (final note in before.notes) {
          final matches = group.notes.where((n) => n.pitch == note.pitch).toList();
          if (matches.length != 1) continue;
          if (!(before.exact && group.exact)) {
            if (note.tie &&
                _slurInstead(
                  staff,
                  mask,
                  before,
                  group,
                  _headY(staff, before, note),
                  _headY(staff, group, matches.single),
                )) {
              emptyNotes.add(note);
            }
            continue;
          }
          if (!note.tie &&
              _tieDrawn(
                staff,
                mask,
                before,
                group,
                _headY(staff, before, note),
                _headY(staff, group, matches.single),
              )) {
            drawn.add(note);
          }
          if (!note.tie && !addImageTies && !diagnostics) {
            decisions[note] = false;
            continue;
          }
          final yA = _headY(staff, before, note), yB = _headY(staff, group, matches.single);
          final evidence = _arc(
            binary,
            staff,
            before.right,
            group.left,
            yA,
            yB,
            peersA: [
              for (final peer in before.notes)
                if (peer != note) _headY(staff, before, peer),
            ],
            peersB: [
              for (final peer in group.notes)
                if (peer != matches.single) _headY(staff, group, peer),
            ],
            strict: !note.tie,
            mask: mask,
            diagnostics: diagnostics,
          );
          checked.add((note, yA, yB, evidence));
        }
        final gap = (group.left - before.right) / staff.averageUnitSize;
        // A chord's slur, or the tie of another chord note, makes the path look unclean although it is plainly empty.
        // Drop such a candidate when the arc seen belongs to a sibling, or when the gap is too long to hide a tie
        // (then half the path seen empty is enough).
        // Short ties of outer notes pushed out by articulations look the same, so they are kept.
        final siblingArc = checked.any((c) => c.$4.arc);
        final slurred = {
          for (final (note, yA, yB, _) in checked)
            if (note.tie && _slurInstead(staff, mask, before, group, yA, yB)) note,
        };
        for (final (note, yA, yB, evidence) in checked) {
          final absent = evidence.clean && !evidence.arc;
          final empty =
              slurred.contains(note) ||
              note.tie && gap >= 4 && evidence.coverage < 0.05 && _plainlyEmpty(staff, mask, before, group, yA, yB) ||
              note.tie &&
                  (absent && gap >= 3 ||
                      before.notes.length > 1 &&
                          evidence.coverage < 0.05 &&
                          evidence.observable >= (gap >= 5 ? 0.45 : 0.9) &&
                          evidence.longestMiss >= 2 &&
                          (siblingArc || gap >= 5));
          final decision = note.tie ? evidence.arc || !evidence.clean && !empty : addImageTies && evidence.arc;
          decisions[note] = decision;
          if (empty) emptyNotes.add(note);
          if (diagnostics)
            probes.add(
              TieProbe(
                measure: before.measure,
                note: note,
                candidate: note.tie,
                decision: decision,
                arcPresent: evidence.arc,
                clean: evidence.clean,
                reason: !note.tie && !addImageTies
                    ? 'adding-disabled'
                    : evidence.arc
                    ? 'arc'
                    : absent
                    ? 'absent'
                    : empty
                    ? 'empty'
                    : 'uncertain',
                gap: gap,
                coverage: evidence.coverage,
                observable: evidence.observable,
                longestMiss: evidence.longestMiss,
                left: before.right,
                right: group.left,
                yA: yA,
                yB: yB,
                unit: staff.averageUnitSize,
                masks: evidence.masks,
                path: evidence.path,
                maskPixels: evidence.maskPixels,
              ),
            );
        }
      }
      previous = group;
    }
  }
  return TieCheck(decisions, unmapped, probes, emptyNotes, drawn);
}

/// How much of the stretch past the right head has thin ink where a curve ending at [y] would run on.
double _goesOn(_LineMask mask, double x1, double u, double side, double y) {
  var on = 0, n = 0;
  for (var x = (x1 + 0.6 * u).round(); x <= x1 + 1.8 * u; x++) {
    n++;
    for (var d = -0.4 * u; d <= 1.3 * u; d++) {
      if (mask.thin(x, (y + side * d).round(), 0) ?? false) {
        on++;
        break;
      }
    }
  }
  return n == 0 ? 0 : on / n;
}

/// The best level curve from the note at [yA] to its partner at [yB], on either side of them: where a tie runs.
(_Fit, double) _tieFit(_LineMask mask, double x0, double x1, double u, double yA, double yB) {
  var best = _Fit.none, side = -1.0;
  for (final s in const [-1.0, 1.0]) {
    final f = _fit(mask, x0, x1, u, s, (yA + s * 0.05 * u, yA + s * 1.0 * u), yB - yA, 0.35 * u, 1.4 * u);
    if (f.score > best.score) (best, side) = (f, s);
  }
  return (best, side);
}

/// Whether nothing like a curve runs between the two heads, on paper clear of staff lines (넉넉히 m033: a ledger-line
/// note struck again).
bool _plainlyEmpty(ScanStaff staff, _LineMask mask, _Group a, _Group b, double yA, double yB) {
  final (tie, _) = _tieFit(mask, a.right, b.left, staff.averageUnitSize, yA, yB);
  return tie.score > 0 && tie.score < 0.1 && tie.seen >= 0.85;
}

/// Whether a tie the reader missed is plainly drawn: a whole curve from head to head that no straight line
/// explains (a staff line, a hairpin, the flat middle of a longer slur) and that ends at the second head.
bool _tieDrawn(ScanStaff staff, _LineMask mask, _Group a, _Group b, double yA, double yB) {
  final u = staff.averageUnitSize, x0 = a.right, x1 = b.left;
  // Between heads closer than that, bits of staff line and beam pass for a curve (넉넉히 m010).
  if (x1 - x0 < 4 * u) return false;
  final (tie, side) = _tieFit(mask, x0, x1, u, yA, yB);
  // A flat one is the edge of a beam or a staff line (기쁘다 m017), a patchy one bits of both (오라 m020).
  if (tie.score < 0.95 || tie.seen < 0.3 || tie.bow < 0.5 * u) return false;
  // Half hidden by staff lines, a flat curve cannot be told from them; a deep one can (쉼 m005, m007).
  if (tie.seen < 0.6 && tie.bow < 0.7 * u) return false;
  final line = _fit(mask, x0, x1, u, side, (tie.yA - 0.4 * u, tie.yA + side * u), yB - yA, 0.35 * u, 0);
  return tie.score - line.score >= 0.25 && _goesOn(mask, x1, u, side, tie.yB) < 0.5;
}

/// Whether the curve drawn between two chords is a slur of their outer notes, not the tie of the note at
/// [yA] (left chord) and [yB] (right chord). A tie is level and hugs its own head; a slur leaves the left
/// chord's top or bottom note and lands on the right chord's, so it is tilted or lies beyond another note.
bool _slurInstead(ScanStaff staff, _LineMask mask, _Group a, _Group b, double yA, double yB) {
  final u = staff.averageUnitSize;
  final x0 = a.right, x1 = b.left;
  if (x1 - x0 < 1.5 * u) return false;
  final ya = [for (final n in a.notes) _headY(staff, a, n)]..sort();
  final yb = [for (final n in b.notes) _headY(staff, b, n)]..sort();
  final (tie, _) = _tieFit(mask, x0, x1, u, yA, yB);
  var slur = _Fit.none;
  for (final side in const [-1.0, 1.0]) {
    final from = side < 0 ? ya.first : ya.last, to = side < 0 ? yb.first : yb.last;
    // One pitch at both ends: that curve is a tie, and the ties of a chord come together.
    if ((to - from - (yB - yA)).abs() < 0.3 * u) continue;
    final f = _fit(mask, x0, x1, u, side, (from + side * 0.2 * u, from + side * 1.9 * u), to - from, 1.1 * u, 2.6 * u);
    if (f.score > slur.score) slur = f;
  }
  return slur.score >= 0.65 && slur.seen >= 0.4 && slur.score - tie.score >= (slur.score >= 0.75 ? 0.3 : 0.5);
}

class _Fit {
  /// Share of the visible columns whose ink lies on the curve, and the share of columns visible at all.
  final double score, seen, yA, yB, bow;
  const _Fit(this.score, this.seen, this.yA, this.yB, this.bow);
  static const none = _Fit(0, 0, 0, 0, 0);
}

/// The best thin curve from x0 to x1 bowing to [side] whose left end lies in [from] and whose right end is
/// [drop] lower than the left, give or take [slack].
_Fit _fit(
  _LineMask mask,
  double x0,
  double x1,
  double u,
  double side,
  (double, double) from,
  double drop,
  double slack,
  double maxBow,
) {
  final step = math.max(1.0, u / 8), tolerance = math.max(1, (0.1 * u).round());
  final lo = math.min(from.$1, from.$2), hi = math.max(from.$1, from.$2);
  final a = x0.ceil() + 1, b = x1.floor() - 1;
  final columns = [for (var x = a; x <= b; x += math.max(1, (b - a) ~/ 48)) x];
  var best = _Fit.none;
  for (var y0 = lo; y0 <= hi; y0 += step) {
    for (var y1 = y0 + drop - slack; y1 <= y0 + drop + slack; y1 += step) {
      for (
        var bow = maxBow == 0 ? 0.0 : (0.07 * (x1 - x0)).clamp(0.3 * u, 0.9 * u).toDouble();
        bow <= maxBow;
        bow += step
      ) {
        // Long slurs are flatter than a parabola.
        for (final flat in const [false, true]) {
          var on = 0, seen = 0;
          for (final x in columns) {
            final t = (x - x0) / (x1 - x0), m = 2 * t - 1;
            final y = (y0 + (y1 - y0) * t + side * bow * (1 - (flat ? m * m * m * m : m * m))).round();
            switch (mask.thin(x, y, tolerance)) {
              case true:
                on++;
                seen++;
              case false:
                seen++;
              case null:
            }
          }
          if (seen < 0.3 * columns.length) continue;
          final score = on / seen;
          if (score > best.score || score == best.score && seen > best.seen * columns.length) {
            best = _Fit(score, seen / columns.length, y0, y1, bow);
          }
        }
      }
    }
  }
  return best;
}

/// Interpolate all five lines, including sloped/curved grids, at the requested x.
List<double> _lines(ScanStaff staff, double x) {
  final grid = staff.grid;
  if (x <= grid.first.x) return grid.first.y;
  for (var i = 1; i < grid.length; i++) {
    if (x > grid[i].x) continue;
    final a = grid[i - 1], b = grid[i];
    final t = (x - a.x) / (b.x - a.x);
    return [for (var j = 0; j < 5; j++) a.y[j] + t * (b.y[j] - a.y[j])];
  }
  return grid.last.y;
}

double _headY(ScanStaff staff, _Group group, NoteOut note) {
  final lines = _lines(staff, group.x);
  final unit = (lines.last - lines.first) / 4;
  // Clef reference pitches: G4, F3 and C4, indexed diatonically from C0.
  final reference = switch (group.clef) {
    'G' => 32,
    'F' => 24,
    _ => 28,
  };
  return lines[5 - group.line] - (note.writtenStep! - reference) * unit / 2;
}

class _LineMask {
  final Binary binary;
  final ScanStaff staff;
  late final double thickness;
  _LineMask(this.binary, this.staff) {
    final runs = <int>[];
    final step = math.max(1, staff.averageUnitSize.round());
    for (var x = math.max(0, staff.minX.ceil()); x <= math.min(binary.w - 1, staff.maxX.floor()); x += step) {
      for (final y in _lines(staff, x.toDouble())) {
        final run = vertical(x, y.round());
        if (run > 0 && run <= staff.averageUnitSize * 0.5) runs.add(run);
      }
    }
    runs.sort();
    thickness = runs.isEmpty ? 1 : runs[runs.length ~/ 2].toDouble();
  }
  bool ink(int x, int y) => x >= 0 && x < binary.w && y >= 0 && y < binary.h && binary.px[y * binary.w + x] != 0;
  int vertical(int x, int y) {
    if (!ink(x, y)) return 0;
    var a = y, b = y;
    final limit = staff.averageUnitSize.ceil();
    while (y - a < limit && ink(x, a - 1)) {
      a--;
    }
    while (b - y < limit && ink(x, b + 1)) {
      b++;
    }
    return b - a + 1;
  }

  /// Whether the ink at the pixel is the blurred edge of a staff line.
  bool _onLine(int x, int y) {
    for (var d = 1; d <= 3; d++) {
      for (final s in const [-1, 1]) {
        if (at(x, y + s * d) == 'staff' && [for (var k = 0; k < d; k++) ink(x, y + s * k)].every((v) => v)) return true;
      }
    }
    return false;
  }

  final _thin = <int, bool?>{};

  /// Whether a thin stroke lies within [tolerance] of the pixel; null where a staff or ledger line hides it.
  bool? thin(int x, int row, int tolerance) {
    final key = row * binary.w + x;
    if (_thin.containsKey(key)) return _thin[key];
    bool? answer = false;
    for (var dy = 0; dy <= tolerance && answer != true; dy++) {
      for (final y in {row - dy, row + dy}) {
        if (at(x, y) != null || _onLine(x, y)) {
          answer = null;
        } else if (ink(x, y) && vertical(x, y) <= math.max(3, 0.45 * staff.averageUnitSize)) {
          answer = true;
          break;
        }
      }
    }
    return _thin[key] = answer;
  }

  final _cache = <int, String?>{};
  final _lineCache = <int, List<double>>{};
  String? at(int x, int row) {
    final key = row * binary.w + x;
    if (_cache.containsKey(key)) return _cache[key];
    return _cache[key] = _at(x, row);
  }

  String? _at(int x, int row) {
    if (row < 0 || row >= binary.h || x < 0 || x >= binary.w) return 'edge';
    final lines = _lineCache.putIfAbsent(x, () => _lines(staff, x.toDouble()));
    final radius = (thickness / 2).ceil() + 1;
    if (lines.any((y) => (row - y).abs() <= radius)) return 'staff';
    final u = (lines.last - lines.first) / 4;
    for (final edge in [lines.first, lines.last]) {
      final n = ((row - edge) / u).round();
      if ((edge == lines.first && n >= 0) || (edge == lines.last && n <= 0)) continue;
      final y = (edge + n * u).round();
      if ((row - y).abs() > 0.4 * u + 1) continue;
      // A ledger is horizontal ink near a head, at an integral staff spacing.
      if (!staff.noteHeads.any((h) => (h.$1 - x).abs() < h.$2 / 2 + 1.5 * u)) continue;
      var best = 0, ledgerY = y;
      for (var dy = -radius; dy <= radius; dy++) {
        var a = x, b = x;
        while (x - a < 3 * u && ink(a - 1, y + dy)) {
          a--;
        }
        while (b - x < 3 * u && ink(b + 1, y + dy)) {
          b++;
        }
        if (ink(x, y + dy) && b - a + 1 > best) {
          best = b - a + 1;
          ledgerY = y + dy;
        }
      }
      if (best >= 0.8 * u) {
        final run = vertical(x, ledgerY);
        final measured = run <= 0.5 * u ? math.max(thickness, run) : thickness;
        if ((row - y).abs() <= (measured / 2).ceil() + 1) return 'ledger';
      }
    }
    return null;
  }
}

class _Evidence {
  final bool arc, clean;
  final double coverage, observable, longestMiss;
  final Set<String> masks;
  final List<(int, double)> path;
  final List<(int, int, String)> maskPixels;
  const _Evidence(
    this.arc,
    this.clean,
    this.coverage,
    this.observable,
    this.longestMiss,
    this.masks,
    this.path,
    this.maskPixels,
  );
}

_Evidence _arc(
  Binary binary,
  ScanStaff staff,
  double left,
  double right,
  double yA,
  double yB, {
  required List<double> peersA,
  required List<double> peersB,
  required bool strict,
  required _LineMask mask,
  required bool diagnostics,
}) {
  final u = staff.averageUnitSize, gap = right - left;
  const unknown = _Evidence(false, false, 0, 0, 0, {'geometry'}, [], []);
  if (u <= 0 || gap < 0.6 * u || gap > (strict ? 12 : 18) * u) return unknown;
  final x0 = left.ceil(), x1 = right.floor();
  if (x0 < 0 || x1 >= binary.w || x1 <= x0) return unknown;
  final width = x1 - x0 + 1, tolerance = math.max(1, (0.12 * u).round());
  _Evidence? best;
  var ambiguous = false;

  for (final side in [-1, 1]) {
    for (final offset in [0.05, 0.15, 0.25, 0.4, 0.55, 0.75, 0.95]) {
      final endA = yA + side * offset * u, endB = yB + side * offset * u;
      if (peersA.any((y) => (endA - y).abs() < offset * u) || peersB.any((y) => (endB - y).abs() < offset * u))
        continue;
      for (final bow in gap < 1.5 * u ? [0.0, 0.15, 0.3, 0.5] : [0.2, 0.35, 0.5, 0.75, 1.0, 1.25]) {
        var covered = 0, visible = 0, miss = 0, longest = 0;
        var first = 0, last = 0, firstVisible = 0, lastVisible = 0;
        var endsMasked = false;
        final masks = <String>{}, path = <(int, double)>[], maskPixels = <(int, int, String)>[];
        final foundPoints = <(double, double)>[];
        for (var x = x0; x <= x1; x++) {
          final t = (x - left) / gap;
          final base = yA + (yB - yA) * t;
          final y = base + side * u * (offset + 4 * bow * t * (1 - t));
          if (diagnostics) path.add((x, y));
          var masked = false;
          for (var dy = -tolerance; dy <= tolerance; dy++) {
            final row = y.round() + dy, kind = mask.at(x, y.round() + dy);
            if (kind != null) {
              masks.add(kind);
              masked = true;
              if (diagnostics) maskPixels.add((x, row, kind));
            }
          }
          if (masked) {
            if (t < 0.2 || t > 0.8) endsMasked = true;
            miss = 0;
            continue;
          }
          visible++;
          if (t < 0.2) firstVisible++;
          if (t > 0.8) lastVisible++;
          int? found;
          for (var dy = -tolerance; dy <= tolerance; dy++) {
            final row = y.round() + dy;
            if (!mask.ink(x, row)) continue;
            if (mask.vertical(x, row) > math.max(3, 0.45 * u)) {
              if (t < 0.2 || t > 0.8) {
                endsMasked = true;
                masks.add('thick-ink');
                if (diagnostics) maskPixels.add((x, row, 'thick-ink'));
              }
              continue;
            }
            if (found == null || dy.abs() < (found - y).abs()) found = row;
          }
          if (found != null) {
            covered++;
            foundPoints.add((t, side * (found - base) / u));
            if (t < 0.2) first++;
            if (t > 0.8) last++;
            miss = 0;
          } else {
            miss++;
            longest = math.max(longest, miss);
          }
        }
        double mean(List<double> values) => values.reduce((a, b) => a + b) / values.length;
        final ends = [
          for (final p in foundPoints)
            if (p.$1 < 0.2 || p.$1 > 0.8) p.$2,
        ];
        final middle = [
          for (final p in foundPoints)
            if (p.$1 >= 0.35 && p.$1 <= 0.65) p.$2,
        ];
        final curved = gap < 1.5 * u || (ends.isNotEmpty && middle.isNotEmpty && mean(middle) - mean(ends) >= 0.15);
        final coverage = visible == 0 ? 0.0 : covered / visible;
        final arc =
            curved &&
            coverage >= (strict ? 0.8 : 0.6) &&
            covered / width >= 0.6 &&
            firstVisible > 0 &&
            lastVisible > 0 &&
            first / firstVisible >= 0.6 &&
            last / lastVisible >= 0.6 &&
            longest <= 0.65 * u;
        final clean = visible / width >= 0.5 && !endsMasked;
        // A partly visible stroke may continue through erased line rows. It is
        // insufficient to confirm a tie, but prevents an absence decision.
        ambiguous |= masks.isNotEmpty && coverage >= 0.25 && covered / width >= 0.1;
        ambiguous |= gap < 1.5 * u && endsMasked;

        final evidence = _Evidence(arc, clean, coverage, visible / width, longest / u, masks, path, maskPixels);
        if (arc) return evidence;
        if (best == null ||
            coverage * evidence.observable > best.coverage * best.observable ||
            (coverage * evidence.observable == best.coverage * best.observable &&
                evidence.observable > best.observable))
          best = evidence;
      }
    }
  }
  if (best == null) return unknown;
  return _Evidence(
    false,
    best.clean && !ambiguous,
    best.coverage,
    best.observable,
    best.longestMiss,
    best.masks,
    best.path,
    best.maskPixels,
  );
}
