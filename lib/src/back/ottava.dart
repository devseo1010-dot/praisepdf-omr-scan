/// 8va/8vb lines printed as text that homr gave no octaveShift token for: the OCR reads "8va" over a
/// staff (or "8vb" under it) and a thin dashed line runs on from it to the passage's end.
library;

import 'dart:math' as math;

import '../types.dart';
import 'lyrics.dart' show headColumns;
import 'notation.dart';
import 'ottava_line.dart';
import 'page_layout.dart';
import 'py_num.dart';

/// Notes of system staff [staff] whose x lies in [x0]..[x1] (page points) move by [shift] semitones.
class OttavaSpan {
  final int staff, shift;
  final double x0, x1, sp;
  const OttavaSpan(this.staff, this.shift, this.x0, this.x1, this.sp);
}

/// The whole token only: "8va", "(8va)", "8vb-", never "8", "8V" (accents), "2nd time 8va" or "loco". The
/// OCR reads the italic superscript "vb" as "u" ("8u", "8ua_"); a "u" with no a/b letter is taken only with
/// its dashed line, and the side of the staff it is on gives the direction.
final _token = RegExp(r'^\(?8\s*(?:v([ab])|u([ab])?)\)*[-_.\s]*$', caseSensitive: false);
final _loco = RegExp(r'^\(?loco\)?\.?$', caseSensitive: false);

/// The 8va/8vb spans the OCR texts of [page] mark on [system] (points; [sysX0]..[sysX1] is its measure
/// extent). [skip] staves already carry homr's own octaveShift tokens. 8va binds to the nearest staff below
/// its text, 8vb to the nearest above, within 7 staff spaces. A line OCR gave no text for is found by its print
/// ([drawnOttavas]) among the page's [staves]. The span runs from the text along its dashed
/// line ([_traceDashes]) and stops at "loco"; a courtesy "(8va)" over the clef starts at the system start.
List<OttavaSpan> ottavaSpans(
  Map<String, dynamic> page,
  List<BackStaff> system,
  GrayImage image,
  double sx,
  double sy,
  double sysX0,
  double sysX1,
  List<bool> skip, {
  List<ScanStaff> staves = const [],
}) {
  final texts = <(String, List<double>)>[
    for (final key in const ['texts', 'rawTexts'])
      for (final t in ((page[key] as List?) ?? const []).whereType<Map>())
        if (t['box'] is List && t['text'] is String) ((t['text'] as String).trim(), _bbox(t['box'] as List)),
  ];
  final locos = [
    for (final (text, b) in texts)
      if (_loco.hasMatch(text)) b,
  ];
  final spans = [for (final st in system) (st.minY * sy, st.maxY * sy)];
  final out = <OttavaSpan>[];
  void add(int k, {required bool above, required double left, required double right}) {
    final sp = (spans[k].$2 - spans[k].$1) / 4;
    final heads = [for (final h in system[k].staff.noteHeads) h.$1 * sx]..sort();
    final firstHead = heads.where((h) => h >= sysX0).firstOrNull;
    final x0 = firstHead != null && left < firstHead - 0.5 * sp ? sysX0 : left - 0.5 * sp;
    out.add(OttavaSpan(k, above ? 12 : -12, x0, right, sp));
  }

  for (final (text, b) in texts) {
    final match = _token.firstMatch(text);
    if (match == null || b[0] < sysX0 - 20 || b[0] > sysX1) continue;
    final letter = (match[1] ?? match[2])?.toLowerCase();
    (double, int, double, bool)? best;
    for (final above in letter == null ? const [true, false] : [letter == 'a']) {
      for (var i = 0; i < spans.length; i++) {
        final (top, bot) = spans[i];
        final sp = (bot - top) / 4;
        final ok = above
            ? b[3] <= top + 0.5 * sp && b[3] > top - 7 * sp
            : b[1] >= bot - 0.5 * sp && b[1] < bot + 7 * sp;
        final dist = above ? top - b[3] : b[1] - bot;
        if (ok && (best == null || dist < best.$1)) best = (dist, i, sp, above);
      }
    }
    if (best == null) continue;
    final (_, k, sp, above) = best;
    if (skip[k]) continue;
    // Another word just left of it on the same line makes it a phrase ("2nd time 8va", "ad lib"), not a line.
    final phrase = texts.any(
      (o) =>
          !_sameBox(o.$2, b) &&
          ((o.$2[1] + o.$2[3]) / 2 - (b[1] + b[3]) / 2).abs() < sp &&
          b[0] - o.$2[2] > 0 &&
          b[0] - o.$2[2] < 4 * sp &&
          !_token.hasMatch(o.$1),
    );
    if (phrase) continue;
    final end = _traceDashes(image, sx, sy, b, sp, sysX1, spans);
    if (letter == null && end == null) continue;
    var x1 = end ?? b[2] + sp;
    for (final lb in locos) {
      if (lb[0] > b[2] && (lb[1] - b[1]).abs() < 6 * sp) x1 = math.min(x1, lb[0]);
    }
    add(k, above: above, left: b[0], right: x1);
  }
  if (staves.isNotEmpty) {
    for (final (k, st) in system.indexed) {
      if (skip[k]) continue;
      for (final above in const [true, false]) {
        for (final (left, _, right) in drawnOttavas(image, st, staves, above: above)) {
          if (out.any((s) => s.staff == k && s.x0 <= right * sx && s.x1 >= left * sx)) continue;
          add(k, above: above, left: left * sx, right: right * sx);
        }
      }
    }
  }
  return out;
}

/// Moves the notes of one measure (display box [x0]..[x1] in points, [length] ticks) that lie under
/// [spans]. A note's x is its notehead column where the columns and onsets pair up one to one, else
/// its onset's share of the measure after the first column. A note moves once, whatever spans overlap.
void applyOttava(
  List<OttavaSpan> spans,
  List<NoteOut> notes,
  List<BackStaff> system,
  double x0,
  double x1,
  double sx,
  int length,
) {
  for (final k in {for (final s in spans) s.staff}) {
    final mine = [
      for (final s in spans)
        if (s.staff == k && x1 >= s.x0 && x0 <= s.x1) s,
    ];
    if (mine.isEmpty) continue;
    final staffNotes = [
      for (final n in notes)
        if (n.staff == k) n,
    ];
    final ticks = {for (final n in staffNotes) n.start}.toList()..sort();
    final cols = headColumns(system[k].staff, x0 / sx, x1 / sx, sx);
    final Map<int, double> pos;
    if (cols.length == ticks.length) {
      pos = {for (var i = 0; i < ticks.length; i++) ticks[i]: cols[i]};
    } else {
      final c0 = cols.isNotEmpty ? cols.first : x0 + 1.5 * mine.first.sp;
      final l = length == 0 ? 1 : length;
      pos = {for (final t in ticks) t: c0 + t / l * (x1 - c0)};
    }
    for (final n in staffNotes) {
      final x = pos[n.start]!;
      final span = mine.where((s) => s.x0 - 0.5 * s.sp <= x && x <= s.x1 + 0.5 * s.sp).firstOrNull;
      if (span != null) n.pitch += span.shift;
    }
  }
}

List<double> _bbox(List box) {
  final xs = [for (final p in box) ((p as List)[0] as num).toDouble()];
  final ys = [for (final p in box) ((p as List)[1] as num).toDouble()];
  return [xs.reduce(math.min), ys.reduce(math.min), xs.reduce(math.max), ys.reduce(math.max)];
}

bool _sameBox(List<double> a, List<double> b) => a[0] == b[0] && a[1] == b[1] && a[2] == b[2] && a[3] == b[3];

/// The x (points) where the thin dashed line right of text box [b] ends, or null without one. Follows thin
/// ink (a dash up to 0.4 space thick, not a stem, head or beam) along the text's row. The row is found from
/// dark ink (< 200); following it takes lighter ink (< 215) too, as scanned dots fade along the line. A gap
/// over 2 staff spaces ends it, the row
/// may drift 0.3 space plus 1% of the run, and a solid run over 3 spaces (a staff line, a hairpin) stops it
/// before that run. Rows on and next to [staffSpans] are never the line's row.
double? _traceDashes(
  GrayImage image,
  double sx,
  double sy,
  List<double> b,
  double spPt,
  double xLimit,
  List<(double, double)> staffSpans,
) {
  final w = image.width, h = image.height;
  final sp = spPt / sx;
  final c0 = (b[2] / sx).toInt() + 1;
  final c1 = math.min((xLimit / sx).toInt(), w - 1);
  var limit = 200;
  bool ink(int r, int c) => r >= 0 && r < h && c >= 0 && c < w && image.pixels[r * w + c] < limit;
  (bool, double?) thinAt(int r, int c) {
    for (final rr in [r, r - 1, r + 1]) {
      if (ink(rr, c)) {
        var a = rr;
        while (a > 0 && ink(a - 1, c)) {
          a--;
        }
        var e = rr;
        while (e < h - 1 && ink(e + 1, c)) {
          e++;
        }
        return (e - a + 1 <= math.max(2, 0.4 * sp), (a + e) / 2);
      }
    }
    return (false, null);
  }

  final staffRows = <int>{
    for (final (t, bot) in staffSpans)
      for (var r = (t / sy).toInt() - 2; r < (bot / sy).toInt() + 3; r++) r,
  };
  (int, int)? best;
  for (var r = (b[1] / sy - 0.2 * sp).toInt(); r < (b[3] / sy).toInt() + 1; r++) {
    if (staffRows.contains(r)) continue;
    var n = 0;
    for (var c = c0; c < math.min(c1, c0 + (8 * sp).toInt()); c++) {
      if (thinAt(r, c).$1) n++;
    }
    if (best == null || n > best.$1) best = (n, r);
  }
  if (best == null || best.$1 < 3) return null;
  final row0 = best.$2.toDouble();
  limit = 215;
  var row = row0;
  int? end, runStart;
  var last = c0;
  for (var c = c0; c <= c1; c++) {
    var (ok, centre) = thinAt(pyRound(row), c);
    if (ok && (centre! - row0).abs() > 0.3 * sp + 0.01 * (c - c0)) ok = false;
    if (ok) {
      if (c - last > 2 * sp) break;
      runStart ??= c;
      if (c - runStart > 3 * sp) {
        end = runStart;
        break;
      }
      row = 0.9 * row + 0.1 * centre!;
      last = c;
      end = c;
    } else {
      runStart = null;
      if (c - last > 2 * sp) break;
    }
  }
  return end == null ? null : end * sx;
}
