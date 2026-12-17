/// How well a reading of a measure covers the noteheads the segmentation saw on the page.
///
/// The decoder reads a staff as a sequence and can leave a note out of a chord, add one or put it a line too high
/// while the rhythm still adds up. The notehead mask is made by another model from the whole page, so a reading that
/// stands on the mask better than another one is the likelier of the two.
library;

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math' as math;
import 'dart:typed_data';

import '../types.dart';
import 'notation.dart';
import 'one_stem.dart' show clefStep;

/// The notehead mask of a page: one bit per pixel, packed for the page file.
String packHeads(GrayImage mask) {
  final bits = Uint8List((mask.pixels.length + 7) ~/ 8);
  for (var i = 0; i < mask.pixels.length; i++) {
    if (mask.pixels[i] != 0) bits[i >> 3] |= 1 << (i & 7);
  }
  return base64Encode(gzip.encode(bits));
}

GrayImage unpackHeads(String packed, int width, int height) {
  final bits = gzip.decode(base64Decode(packed));
  final out = Uint8List(width * height);
  for (var i = 0; i < out.length; i++) {
    if (bits[i >> 3] & (1 << (i & 7)) != 0) out[i] = 1;
  }
  return GrayImage(width, height, out);
}

/// The mask around one staff within one measure. [above] and [below] bound the rows whose heads belong to the staff.
class HeadMatch {
  final ScanStaff staff;
  final String clef;
  final int line;
  final double x0, x1;
  late final int _left, _top, _w, _h;
  late final Uint8List _mask; // window pixels holding a head
  Uint8List? _ink, _faint;
  late final int _from, _to; // rows of the window whose heads count against a reading that has no note there
  late final double unit;
  List<double> columns = const []; // centre x, in page pixels

  /// [page] tells a hollow head the segmentation left out from a place with no head at all.
  HeadMatch(
    GrayImage mask,
    this.staff,
    double above,
    double below,
    this.x0,
    this.x1,
    this.clef,
    this.line, {
    GrayImage? page,
  }) {
    final units = [for (final p in staff.grid) (p.y.last - p.y.first) / 4]..sort();
    unit = units[units.length ~/ 2];
    final lines = _lines((x0 + x1) / 2) ?? staff.grid.first.y;
    _left = math.max(0, x0.floor());
    final right = math.min(mask.width, x1.ceil());
    _top = math.max(0, (lines.first - 9 * unit).floor());
    final bottom = math.min(mask.height, (lines.last + 9 * unit).ceil());
    _w = math.max(0, right - _left);
    _h = math.max(0, bottom - _top);
    _mask = Uint8List(_w * _h);
    for (var y = 0; y < _h; y++) {
      for (var x = 0; x < _w; x++) {
        _mask[y * _w + x] = mask.pixels[(y + _top) * mask.width + x + _left] != 0 ? 1 : 0;
      }
    }
    if (page != null) {
      _ink = Uint8List(_w * _h);
      _faint = Uint8List(_w * _h); // thin lines come out gray
      for (var y = 0; y < _h; y++) {
        for (var x = 0; x < _w; x++) {
          final gray = page.pixels[(y + _top) * page.width + x + _left];
          _ink![y * _w + x] = gray < 128 ? 1 : 0;
          _faint![y * _w + x] = gray < 200 ? 1 : 0;
        }
      }
    }
    _from = math.max(0, (above - _top).round());
    _to = math.min(_h, (below - _top).round());
  }

  /// The staff lines at [x]. Where some were found in the wrong place, the others say where they run.
  List<double>? _lines(double x) {
    final found = staff.getAt(x)?.y;
    if (found == null) return null;
    final middles = [for (var i = 0; i < 5; i++) found[i] + (2 - i) * unit]..sort();
    final even = [for (var i = 0; i < 5; i++) middles[2] + (i - 2) * unit];
    return List.generate(5, (i) => i).any((i) => (found[i] - even[i]).abs() > 0.15 * unit) ? even : found;
  }

  /// The notehead columns: of the rows that belong to the staff, and of those a note at one of [steps] would take
  /// (a high note reaches past the middle between two staves).
  List<double> _columns(Set<int> steps) {
    final rows = List.generate(_h, (y) => y >= _from && y < _to), middle = (x0 + x1) / 2;
    for (final step in steps) {
      final y = _y(middle, step)?.y;
      if (y == null) continue;
      for (var r = (y - 0.4 * unit - _top).round(); r <= y + 0.4 * unit - _top; r++) {
        if (r >= 0 && r < _h) rows[r] = true;
      }
    }
    final out = <double>[];
    int? start;
    for (var x = 0; x <= _w; x++) {
      var n = 0;
      if (x < _w) {
        for (var y = 0; y < _h; y++) {
          if (rows[y]) n += _mask[y * _w + x];
        }
      }
      if (n >= 2) {
        start ??= x;
      } else if (start != null) {
        final width = (x - start).toDouble();
        if (width >= 0.6 * unit) {
          final parts = math.max(1, (width / (1.35 * unit)).round());
          for (var i = 0; i < parts; i++) {
            out.add(_left + start + width * (i + 0.5) / parts);
          }
        }
        start = null;
      }
    }
    return out;
  }

  /// Where a head at [step] stands near [x], beyond the staff by the ledger lines printed there, and how far it may
  /// be off. Bare when it should stand on a ledger line that is not there.
  ({double y, double off, bool bare})? _y(double x, int step) {
    final lines = _lines(x), reference = clefStep[clef];
    if (lines == null || reference == null) return null;
    final y = lines[5 - line] - (step - reference) * unit / 2;
    if (y >= lines.first - 0.75 * unit && y <= lines.last + 0.75 * unit) return (y: y, off: 0.1, bare: false);
    final side = y > lines.last ? 1.0 : -1.0;
    final outer = side > 0 ? lines.last : lines.first, beyond = ((y - outer) * side * 2 / unit).round();
    var at = outer, off = 0.1, bare = false;
    for (var i = 0; i < beyond ~/ 2; i++) {
      final next = _ledger(x, at, side);
      // Engravers and copies space the ledger lines a little wider or closer than the staff.
      if (next == null) off = math.min(0.3, off + 0.06);
      at = next ?? at + side * unit;
      bare = next == null && beyond.isEven;
    }
    return (y: at + side * beyond.remainder(2) * unit / 2, off: off, bare: bare);
  }

  void _ellipse(double x, double y, void Function(int at) visit) {
    final rx = 0.66 * unit, ry = 0.5 * unit, cx = x - _left, cy = y - _top;
    for (var py = math.max(0, (cy - ry).floor()); py <= math.min(_h - 1, cy + ry); py++) {
      final dy = (py - cy) / ry, reach = 1 - dy * dy;
      if (reach <= 0) continue;
      final half = rx * math.sqrt(reach);
      for (var px = math.max(0, (cx - half).ceil()); px <= math.min(_w - 1, cx + half); px++) {
        visit(py * _w + px);
      }
    }
  }

  double _under(Uint8List pixels, double x, double y) {
    var on = 0, all = 0;
    _ellipse(x, y, (at) {
      all++;
      on += pixels[at];
    });
    return all == 0 ? 0 : on / all;
  }

  final _places = <(double, int), (double, double, double)>{};

  /// How much of a head at [step] near [x] the mask holds, and where it holds most.
  (double, double, double) _place(double x, int step) => _places[(x, step)] ??= () {
    final at = _y(x, step);
    if (at == null) return (0.0, x, 0.0);
    final (:y, off: reach, bare: _) = at;
    var best = (-1.0, x, y);
    for (final dy in [0.0, -reach, reach]) {
      for (final dx in const [0.0, -0.3, 0.3]) {
        final v = _under(_mask, x + dx * unit, y + dy * unit);
        if (v > best.$1 + 0.02) best = (v, x + dx * unit, y + dy * unit);
      }
    }
    return best;
  }();

  double _cover(double x, int step) => _place(x, step).$1;

  /// Whether a head stands on the page that the reading has no note for, or a note in the reading where no head is.
  bool doubtful = false;

  /// How much of the head the mask holds at the note of the last reading where it holds least.
  double least = 1;

  /// Where the last reading left a head unread (page pixels); null when it left none.
  (double, double)? unread;

  /// The step a note was read at whose head is the one at [unread]; null when no note was read for that head.
  int? misread;

  /// The step of a note of the last reading where the page has neither a head nor the ink of one.
  int? absent;

  /// The middle of the head seen near ([x], [y]), where a head covers the mask best.
  (double, double) _middle(double x, double y) {
    var most = 0.0, n = 0, sx = 0.0, sy = 0.0;
    for (var dy = -0.4; dy <= 0.41; dy += 0.1) {
      for (var dx = -0.3; dx <= 0.31; dx += 0.1) {
        final v = _under(_mask, x + dx * unit, y + dy * unit);
        if (v > most + 0.005) (most, n, sx, sy) = (v, 0, 0, 0);
        if (v < most - 0.005) continue;
        (n, sx, sy) = (n + 1, sx + dx, sy + dy);
      }
    }
    return n == 0 ? (x, y) : (x + sx / n * unit, y + sy / n * unit);
  }

  /// A head on the page that none of the notes drawn in [drawn] explains.
  (double, double)? _unread(Uint8List drawn) {
    final near = (0.22 * unit).round();
    for (final x in columns) {
      final from = math.max(0, (x - 0.75 * unit).round() - _left),
          to = math.min(_w - 1, (x + 0.75 * unit).round() - _left);
      var rows = 0, area = 0, sum = 0;
      for (var y = _from; y <= _to; y++) {
        var n = 0;
        if (y < _to) {
          for (var c = from; c <= to; c++) {
            final p = y * _w + c;
            if (_mask[p] == 0 || drawn[p] == 1) continue;
            final above = y >= near && drawn[p - near * _w] == 1, below = y + near < _h && drawn[p + near * _w] == 1;
            if (!above && !below) {
              n++;
              sum += c;
            }
          }
        }
        final full = n >= 0.45 * unit;
        if (full) {
          rows++;
          area += n;
        }
        if (!full || rows >= unit) {
          // Heads a third apart run into one another: each has its own height.
          final end = full ? y + 1 : y;
          if (rows >= 0.55 * unit && area >= 0.5 * unit * unit) {
            final (hx, hy) = _middle(_left + sum / area, _top + end - (rows + 1) / 2);
            final lines = _lines(hx)!;
            final inside = hy > lines.first - 0.25 * unit && hy < lines.last + 0.25 * unit;
            if (inside || _ink == null || _beyond(hx, hy, drawn) != null) {
              return (hx, hy);
            }
          }
          rows = area = sum = 0;
        }
      }
    }
    return null;
  }

  /// The head beyond the staff nearest to the place [at] a note was read at, when none of the notes in [drawn] has it.
  (double, double)? _further((double, double) at, Uint8List drawn) {
    final (x, y) = at;
    final lines = _lines(x);
    if (lines == null || y > lines.first - 0.75 * unit && y < lines.last + 0.75 * unit) return null;
    for (var d = 0.4; d <= 3; d += 0.1) {
      for (final side in [1, -1]) {
        final there = y + side * d * unit;
        if (_under(_mask, x, there) < 0.6 || _under(drawn, x, there) > 0.2) continue;
        final (hx, hy) = _middle(x, there);
        if (stepAt(hx, hy) != null) return (hx, hy);
      }
    }
    return null;
  }

  /// Whether the ledger line of a note read at ([x], [y]) is printed though no other note needs it: the head is there and
  /// was lost in copying.
  bool _held(double x, double y, Uint8List drawn) {
    final lines = _lines(x);
    if (lines == null || y > lines.first - 0.75 * unit && y < lines.last + 0.75 * unit) return false;
    final ink = _faint, side = y > lines.last ? 1.0 : -1.0;
    if (ink == null) return false;
    double? at;
    for (var d = -0.2; d <= 0.75 && at == null; d += 0.05) {
      final row = (y - side * d * unit - _top).round();
      if (row < 0 || row >= _h) continue;
      var on = 0, all = 0;
      for (var c = (x - 0.5 * unit - _left).round(); c <= x + 0.5 * unit - _left; c++) {
        if (c < 0 || c >= _w) continue;
        all++;
        on += ink[row * _w + c];
      }
      if (on > 0.8 * all) at = (row + _top).toDouble();
    }
    if (at == null || (side > 0 ? at - lines.last : lines.first - at) < 0.6 * unit) return false;
    for (var row = (at - side * 0.3 * unit - _top).round(); row >= 0 && row < _h; row += side.round()) {
      final p = row * _w + (x - _left).round();
      if (drawn[p] == 1 && (row + _top - y).abs() > 0.5 * unit) return false;
    }
    return true;
  }

  /// The ledger line after the line at [at], above ([side] -1) or below it (1), seen on one side of a head at [x] or on
  /// [both].
  double? _ledger(double x, double at, double side, {bool both = false}) {
    final ink = _faint;
    if (ink == null) return null;
    double line(double from, double to, int row) {
      var on = 0, all = 0;
      for (var c = (x + from * unit - _left).round(); c <= x + to * unit - _left; c++) {
        if (c < 0 || c >= _w) continue;
        all++;
        on += ink[row * _w + c];
      }
      return all == 0 ? 0 : on / all;
    }

    bool dark(int row) {
      if (row < 0 || row >= _h) return false;
      final left = line(-0.9, -0.72, row), right = line(0.72, 0.9, row);
      return (both ? math.min(left, right) : math.max(left, right)) >= 0.6;
    }

    for (var off = 0.0; off <= 0.3; off += 0.05) {
      for (final d in [1 - off, 1 + off]) {
        final row = (at + side * d * unit - _top).round();
        if (!dark(row)) continue;
        var first = row, last = row;
        while (row - first < 0.2 * unit && dark(first - 1)) {
          first--;
        }
        while (last - row < 0.2 * unit && dark(last + 1)) {
          last++;
        }
        return _top + (first + last) / 2;
      }
    }
    return null;
  }

  /// How many lines and spaces beyond the staff's outer line the head at ([x], [y]) stands, counted on its ledger
  /// lines. Null where they are missing, or run on past the head with no note of [drawn] out there: the head belongs
  /// to the staff above or below.
  int? _beyond(double x, double y, [Uint8List? drawn]) {
    final ink = _ink, lines = _lines(x);
    if (ink == null || lines == null) return null;
    final down = y > lines.last, side = down ? 1.0 : -1.0, outer = down ? lines.last : lines.first;
    var at = outer, count = 0, missed = false;
    while ((y - at) * side > 0.72 * unit) {
      var next = _ledger(x, at, side);
      if (next == null) {
        // One of them may be too thin to see, not the one by the head.
        if (missed || (y - at) * side < 1.72 * unit) return null;
        (missed, next) = (true, at + side * unit);
      }
      at = next;
      count++;
    }
    final rest = (y - at) * side / unit;
    if (rest.abs() > 0.2 && rest.abs() < 0.3) return null; // neither on the line nor beside it
    if (drawn != null && (rest < -0.25 || _ledger(x, at, side, both: true) != null)) {
      var further = false;
      for (var row = (y + side * 0.9 * unit - _top).round(); row >= 0 && row < _h; row += side.round()) {
        further = further || drawn[row * _w + (x - _left).round()] == 1;
      }
      if (!further) return null;
    }
    return 2 * count +
        (rest > 0.25
            ? 1
            : rest < -0.25
            ? -1
            : 0);
  }

  /// The line or space the head seen at ([x], [y]) stands on, where the mask leaves no doubt about it.
  int? stepAt(double x, double y) {
    final lines = _lines(x), reference = clefStep[clef];
    if (lines == null || reference == null || _under(_mask, x, y) < 0.8) return null;
    int on(double at) => reference + ((lines[5 - line] - at) * 8 / (lines.last - lines.first)).round();
    if (y > lines.first - 0.75 * unit && y < lines.last + 0.75 * unit) return on(y);
    final beyond = _beyond(x, y);
    return beyond == null ? null : (y > lines.last ? on(lines.last) - beyond : on(lines.first) + beyond);
  }

  /// Whether the head at ([x], [y]) is filled, or null without the page.
  bool? filled(double x, double y) {
    final ink = _ink;
    if (ink == null) return null;
    var on = 0, all = 0;
    for (var r = (y - 0.15 * unit - _top).round(); r <= y + 0.15 * unit - _top; r++) {
      for (var c = (x - 0.2 * unit - _left).round(); c <= x + 0.2 * unit - _left; c++) {
        if (r < 0 || r >= _h || c < 0 || c >= _w) continue;
        all++;
        on += ink[r * _w + c];
      }
    }
    return all > 0 && on > 0.7 * all;
  }

  /// Whether no accidental is printed before the head at ([x], [y]). A roll sign is no accidental: it runs on past one.
  bool plainBefore(double x, double y) {
    final ink = _ink, lines = _lines(x);
    if (ink == null || lines == null) return false;
    final half = (lines.last - lines.first) / 8;
    // Past the barline the measure starts with.
    final from = math.max(0.5 * unit, x - 2.4 * unit - _left).round(),
        to = (x - 1.1 * unit - _left).round(); // a whole note is wide
    if (to <= from) return true;
    final dark = Uint8List(_h);
    for (var r = 0; r < _h; r++) {
      final steps = (r + _top - lines.first) / half;
      // On a staff or ledger line what stands around it counts.
      if (r > 0 && (steps - 2 * (steps / 2).round()).abs() < 0.4) {
        dark[r] = dark[r - 1];
        continue;
      }
      var on = 0;
      for (var c = from; c <= to; c++) {
        on += ink[r * _w + c];
      }
      dark[r] = on > 0.04 * (to - from + 1) ? 1 : 0;
    }
    final at = (y - _top).round(), reach = (0.35 * unit).round();
    var any = false;
    for (var r = math.max(0, at - reach); r <= math.min(_h - 1, at + reach); r++) {
      any = any || dark[r] == 1;
    }
    if (!any) return true;
    var top = at, end = at;
    while (top > 0 && dark[top - 1] == 1) {
      top--;
    }
    while (end < _h - 1 && dark[end + 1] == 1) {
      end++;
    }
    if (end - top > 3.4 * unit) return true;
    // A lone dot lengthens the note before: an accidental leaves ink above or below it too, however badly it is copied.
    if (end - top > 0.6 * unit) return false;
    for (var r = math.max(0, at - (1.6 * unit).round()); r <= math.min(_h - 1, at + 1.6 * unit); r++) {
      if ((r < top || r > end) && dark[r] == 1) return false;
    }
    return true;
  }

  /// The shared area of the heads the reading calls for and the heads seen, over the area of both together:
  /// 1 when they are the same, null when the reading has no notes or does not say where they are written.
  double? fit(List<Ev> events, int length) {
    final at = <int, List<int>>{}; // a unison of two voices has two heads
    final hollow = <(int, int)>{};
    for (final n in eventsToNotes(events, length).$1) {
      if (n.start >= length) continue;
      if (n.writtenStep == null) return null;
      at.putIfAbsent(n.start, () => []).add(n.writtenStep!);
      if (n.duration >= 960) hollow.add((n.start, n.writtenStep!));
    }
    if (at.isEmpty || clefStep[clef] == null || _w == 0 || _h == 0) return null;
    final starts = at.keys.toList()..sort(), groups = [for (final t in starts) at[t]!..sort()];
    columns = _columns({for (final g in groups) ...g});
    final places = _align(groups);
    final drawn = Uint8List(_w * _h);
    doubtful = false;
    (double, double)? beside, gone;
    misread = absent = null;
    least = 1;
    for (var i = 0; i < groups.length; i++) {
      for (final step in groups[i]) {
        final x = places[i].isEmpty ? null : places[i].reduce((a, b) => _cover(b, step) > _cover(a, step) ? b : a);
        if (x == null) {
          // No head stands where this onset should be: its area counts against the reading.
          _missing += math.pi * 0.66 * 0.5 * unit * unit;
          doubtful = doubtful || places.any((p) => p.isNotEmpty); // a mask with no head at all says nothing
          continue;
        }
        final (here, hx, hy) = _place(x, step);
        least = math.min(least, here);
        // The mask misses hollow heads now and then; their ring is on the page all the same.
        final open = hollow.contains((starts[i], step)), ring = open && _ink != null && _under(_ink!, hx, hy) >= 0.3;
        if (here < 0.3 && !ring) {
          doubtful = true;
          if (here < 0.15 && _ink != null && _under(_ink!, hx, hy) < 0.25) {
            absent = step;
            gone = (hx, hy);
          }
        }
        for (final next in [step - 1, step + 1]) {
          // Two notes a step apart stand side by side; in one place there is one of them.
          if (!open && here < 0.5 && groups[i].contains(next) && _cover(x, next) > math.max(0.8, here + 0.3)) {
            final apart =
                places[i].any((o) => o != x && math.max(_cover(o, step), _cover(o, next)) > 0.6) ||
                _ink != null && [-1.2, 1.2].any((d) => _under(_ink!, hx + d * unit, hy) > 0.5);
            if (!apart) {
              doubtful = true;
              absent = step;
            }
          }
          // The head stands closer to the line or space beside the one that was read, and it is no other note's.
          final own = groups[i].every((s) => s == step || (s - next).abs() > 1), there = _cover(x, next);
          final bare = _ink != null && (_y(x, step)?.bare ?? false) && !(_y(x, next)?.bare ?? false);
          if (own && (here < 0.4 && there > here + 0.3 || bare && there > math.max(here, 0.8))) {
            if (bare) {
              beside = _middle(hx, hy);
              misread = step;
            }
            doubtful = true;
          }
        }
        _ellipse(hx, hy, (p) => drawn[p] = 1);
        // Between the two notes of a third the mask is full too: the note a step from both stands beside them.
        for (final other in places[i]) {
          final (cover, ox, oy) = _place(other, step);
          if (other != x && cover > 0.7) _ellipse(ox, oy, (p) => drawn[p] = 1);
        }
      }
    }
    if (gone case final at? when beside == null && absent != null) {
      // Its head may stand further out than it was read, or be lost while its ledger line is not.
      beside = _further(at, drawn);
      if (beside != null) misread = absent;
      if (beside != null || _held(at.$1, at.$2, drawn)) absent = null;
    }
    unread = beside ?? _unread(drawn);
    doubtful = doubtful || unread != null;
    var both = 0, any = 0.0;
    for (var y = 0; y < _h; y++) {
      final counts = y >= _from && y < _to;
      for (var x = 0; x < _w; x++) {
        final p = y * _w + x;
        if (drawn[p] == 1) {
          any++;
          both += _mask[p];
        } else if (counts && _mask[p] == 1) {
          any++;
        }
      }
    }
    any += _missing;
    _missing = 0;
    return any == 0 ? null : both / any;
  }

  double _missing = 0;

  /// The columns each onset stands on, in order: one, or two side by side for a second or two voices.
  List<List<double>> _align(List<List<int>> groups) {
    final n = groups.length, m = columns.length;
    final cover = [
      for (final g in groups)
        [
          for (final x in columns) [for (final s in g) _cover(x, s)],
        ],
    ];
    double mean(List<double> v) => v.isEmpty ? 0 : v.reduce((a, b) => a + b) / v.length;
    final best = List.generate(n + 1, (_) => List.filled(m + 1, 0.0));
    final move = List.generate(n + 1, (_) => List.filled(m + 1, 0));
    for (var i = n; i >= 0; i--) {
      for (var j = m; j >= 0; j--) {
        if (i == n) {
          best[i][j] = -0.6 * (m - j);
          continue;
        }
        var value = best[i + 1][j] - 1, how = 0; // the onset has no column
        if (j < m) {
          final skip = best[i][j + 1] - 0.6;
          if (skip > value) (value, how) = (skip, 3);
          final one = best[i + 1][j + 1] + mean(cover[i][j]);
          if (one > value) (value, how) = (one, 1);
          if (j + 1 < m && groups[i].length > 1 && columns[j + 1] - columns[j] < 1.9 * unit) {
            final two =
                best[i + 1][j + 2] +
                mean([for (var k = 0; k < groups[i].length; k++) math.max(cover[i][j][k], cover[i][j + 1][k])]);
            if (two > value) (value, how) = (two, 2);
          }
        }
        best[i][j] = value;
        move[i][j] = how;
      }
    }
    final out = [for (var i = 0; i < n; i++) <double>[]];
    for (var i = 0, j = 0; i < n;) {
      switch (move[i][j]) {
        case 1:
          out[i++].add(columns[j++]);
        case 2:
          out[i++].addAll([columns[j], columns[j + 1]]);
          j += 2;
        case 3:
          j++;
        default:
          i++;
      }
    }
    return out;
  }
}

/// What a measure sounds like, for comparing readings.
String soundOf(List<Ev> events, int length) =>
    ([for (final n in eventsToNotes(events, length).$1) '${n.start}/${n.pitch}/${n.duration}']..sort()).join(',');

/// The x of each onset of a reading, or null when the onsets and the printed notehead columns [heads] do not pair up.
Map<int, double>? _onsetsAt(List<Ev> events, int length, List<double> heads) {
  final ticks = {
    for (final n in eventsToNotes(events, length).$1)
      if (n.start < length) n.start,
  }.toList()..sort();
  return ticks.length == heads.length ? Map.fromIterables(ticks, heads) : null;
}

/// How far [events] on [staff] stands from where the notes of the measure are printed: 0 when its onsets are in line with
/// the other staves, 3 at most. An engraver puts notes that sound together at one x on every staff. [readings] and their
/// notehead columns [heads] (in staff spaces) are those of the whole system.
int outOfLine(int staff, List<Ev> events, int length, List<List<Ev>?> readings, List<List<double>> heads) {
  const unplaced = 3;
  final own = _onsetsAt(events, length, heads[staff]);
  if (own == null) return unplaced;
  var count = 0;
  for (var k = 0; k < readings.length; k++) {
    final other = k == staff || readings[k] == null ? null : _onsetsAt(readings[k]!, length, heads[k]);
    other?.forEach((tb, xb) {
      own.forEach((ta, xa) {
        if (ta == tb ? (xa - xb).abs() > 1.3 : (ta < tb ? xa > xb + 0.5 : xb > xa + 0.5)) count++;
      });
    });
  }
  return math.min(unplaced, count);
}

/// The pitch of a written step without an accidental.
int _plainPitch(int step) => 12 * (step ~/ 7 + 1) + const [0, 2, 4, 5, 7, 9, 11][step % 7];

/// [reading] with the accidentals and slurs of [first] on the notes both have: a copy read for its noteheads can lose a
/// key signature or a sharp the first reading saw, and the curve into the next measure.
List<Ev> keepingPitches(List<Ev> reading, List<Ev> first) {
  final pitches = <int, Set<int>>{}, slurs = <(int, int), Set<String>>{};
  for (final e in first) {
    if (e.pitch == null || e.writtenStep == null) continue;
    (pitches[e.writtenStep!] ??= {}).add(e.pitch!);
    (slurs[(e.writtenStep!, e.dur)] ??= {}).add(e.slur);
  }
  Ev kept(Ev e) {
    final pitch = pitches[e.writtenStep], slur = slurs[(e.writtenStep, e.dur)];
    final p = pitch?.length == 1 ? pitch!.single : e.pitch, s = slur?.length == 1 ? slur!.single : e.slur;
    return p == e.pitch && s == e.slur ? e : Ev(p, e.dur, s, e.writtenStep, e.staccato);
  }

  final out = [for (final e in reading) e.pitch == null || e.writtenStep == null ? e : kept(e)];
  // An octave in one chord has one accidental, whichever of its notes the copy showed it on.
  int lift(Ev e) => e.pitch! - _plainPitch(e.writtenStep!);
  for (var from = 0; from < out.length;) {
    var to = from + 1;
    while (to + 1 < out.length && out[to].isChord) {
      to += 2;
    }
    final notes = [
      for (var i = from; i < to; i++)
        if (out[i].pitch != null && out[i].writtenStep != null) i,
    ];
    for (final i in notes) {
      for (final o in notes) {
        if (lift(out[i]) != 0 || lift(out[o]) == 0 || (out[i].writtenStep! - out[o].writtenStep!) % 7 != 0) continue;
        final e = out[i];
        out[i] = Ev(e.pitch! + lift(out[o]), e.dur, e.slur, e.writtenStep, e.staccato);
      }
    }
    from = to;
  }
  return out;
}

/// The reading to take in place of [first] when the noteheads of the measure and [first] disagree: one of [others]
/// that fills the measure, that [accept] lets pass and that leaves no head unread and no note without a head. Of those
/// that cover the heads equally well it is the one read most often. Null keeps [first]. [others] are read only as far
/// as needed.
List<Ev>? readingOnHeads(
  HeadMatch match,
  List<Ev> first,
  int length,
  Iterable<List<Ev>> others, {
  bool Function(List<Ev>)? accept,
}) {
  final least = match.fit(first, length);
  if (least == null || !match.doubtful) return null;
  final good = <({List<Ev> events, double fit, String sound})>[];
  for (final other in others) {
    final events = keepingPitches(other, first);
    if (events.isEmpty || measureTotal(events) != length) continue;
    final fit = match.fit(events, length);
    final passes = fit != null && !match.doubtful && fit >= least + 0.01 && (accept == null || accept(events));
    if (!passes) continue;
    final sound = soundOf(events, length), again = good.any((g) => g.sound == sound);
    good.add((events: events, fit: fit, sound: sound));
    if (again) break;
  }
  final most = good.fold(0.0, (v, g) => math.max(v, g.fit));
  final level = good.where((g) => g.fit > most - 0.03);
  List<Ev>? pick;
  var votes = 0;
  for (final g in level) {
    final n = level.where((o) => o.sound == g.sound).length;
    if (n > votes) (votes, pick) = (n, g.events);
  }
  return pick;
}

/// [first] with the heads it left unread written in and the chord notes without one left out, or null when that does not
/// settle the measure.
///
/// Only what the page leaves no choice about is written: a head that stands whole on one line or space, with no
/// accidental before it, joins the notes of the onset it stands at, or gives its pitch to a note read where no head is or
/// without a pitch ([unpitched]).
List<Ev>? withHeadsSeen(HeadMatch match, List<Ev> first, int length, int key, {bool unpitched = false}) {
  var events = first;
  var fit = match.fit(events, length);
  if (fit == null || !match.doubtful) return null;
  // A head the mask shows badly may hide that a note was written in for another one.
  var sure = 0.5;
  final before = match.least;
  for (var changes = 0; match.doubtful; changes++) {
    if (changes == 4) return null;
    if (match.absent case final step?) {
      // A chord note nothing is printed for goes.
      List<Ev>? best;
      var most = fit!;
      for (var i = 0; i < events.length; i++) {
        if (events[i].writtenStep != step) continue;
        final before = i > 0 && events[i - 1].isChord;
        if (!before && !(i + 1 < events.length && events[i + 1].isChord)) continue;
        final tried = [...events.take(before ? i - 1 : i), ...events.skip(before ? i + 1 : i + 2)];
        final f = measureTotal(tried) == measureTotal(first) ? match.fit(tried, length) : null;
        if (f != null && f > most) (most, best) = (f, tried);
      }
      if (best == null) return null;
      events = best;
      fit = match.fit(events, length);
      continue;
    }
    final seen = match.unread;
    if (seen == null) return null;
    final (x, y) = seen;
    final step = match.stepAt(x, y), misread = match.misread;
    if (step == null || !match.plainBefore(x, y)) return null;
    final letter = step % 7, plain = _plainPitch(step);
    final lift = key > 0 && 'FCGDAEB'.substring(0, math.min(key, 7)).contains('CDEFGAB'[letter])
        ? 1
        : key < 0 && 'BEADGCF'.substring(0, math.min(-key, 7)).contains('CDEFGAB'[letter])
        ? -1
        : 0;
    // An accidental on the same letter elsewhere in the measure may count for this head too.
    if (events.any((e) {
      final own = e.writtenStep;
      return e.pitch != null && own != null && own % 7 == letter && e.pitch! - _plainPitch(own) != lift;
    })) {
      return null;
    }
    Ev note(int dur) => Ev(plain + lift, dur, '', step);
    List<Ev>? best;
    // Where a ledger line is missing the two places look much alike, and the lines decide.
    var most = fit! + (misread == null ? 0.01 : -0.03);
    for (var i = 0; i < events.length; i++) {
      final e = events[i], rest = events.skip(i + 1);
      // A hollow head joins or replaces a half or whole note, a filled one a shorter note.
      if (e.isChord || match.filled(x, y) == e.dur >= 960) continue;
      if (misread != null && e.writtenStep != misread) continue;
      final lastOfOnset = misread == null && (i + 1 == events.length || !events[i + 1].isChord);
      for (final tried in [
        if (e.pitch != null) [...events.take(i), Ev(plain + lift, e.dur, e.slur, step, e.staccato), ...rest],
        if (e.pitch != null && lastOfOnset) [...events.take(i + 1), Ev.chord, note(e.dur), ...rest],
        if (e.pitch == null && unpitched && lastOfOnset && (i == 0 || !events[i - 1].isChord))
          [...events.take(i), note(e.dur), ...rest],
      ]) {
        final f = match.fit(tried, length);
        if (f != null && f > most) (most, best) = (f, tried);
      }
    }
    if (best == null) return null;
    // Moving a note to its head leaves the others as they were.
    if (changes == 0 && misread != null) sure = math.min(0.5, before + 0.01);
    if (misread == null) sure = 0.5;
    events = best;
    fit = match.fit(events, length);
  }
  return match.least >= sure && measureTotal(events) == measureTotal(first) ? events : null;
}
