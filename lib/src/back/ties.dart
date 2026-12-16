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
  const TieCheck(this.decisions, this.unmapped, [this.probes = const [], this.empty = const {}]);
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
  const _Group(this.notes, this.left, this.right, this.clef, this.line, this.measure);
  double get x => (left + right) / 2;
}

/// Returns decisions without mutating notes or pixels. Empty groups are rests and break adjacency.
/// Call once per system staff, after the legacy rules have proposed all candidate ties.
TieCheck checkStaffTies(Binary binary, ScanStaff staff, List<TieMeasure> measures, {bool diagnostics = false}) {
  final probes = <TieProbe>[];
  final mask = _LineMask(binary, staff);
  final decisions = <NoteOut, bool>{};
  final emptyNotes = <NoteOut>{};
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
    } else if (List.generate(sounding.length, (i) => i).any((i) => sounding[i].length != clusters[i].length)) {
      reason = 'head count differs within a chord';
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
    if (measure.groups.isEmpty) previous = null;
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
      );
      final before = previous;
      if (before != null) {
        final checked = <(NoteOut, double, double, _Evidence)>[];
        for (final note in before.notes) {
          final matches = group.notes.where((n) => n.pitch == note.pitch).toList();
          if (matches.length != 1) continue;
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
        for (final (note, yA, yB, evidence) in checked) {
          final absent = evidence.clean && !evidence.arc;
          final empty =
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
  return TieCheck(decisions, unmapped, probes, emptyNotes);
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
