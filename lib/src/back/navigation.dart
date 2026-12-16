/// Placement of saved navigation observations. Does not read images with native services.
library;

import 'dart:math' as math;
import 'package:omr_core/omr_core.dart';
import '../types.dart';
import 'page_layout.dart';
import 'notation.dart';

class _System {
  final int page;
  final double previousBottom, top, bottom, sp;
  final List<int> measures;
  _System(this.page, this.previousBottom, this.top, this.bottom, this.sp, this.measures);
}

class _Text {
  final NavigationText mark;
  final int measure;
  final double left, right, top, bottom;
  _Text(this.mark, this.measure, this.left, this.right, this.top, this.bottom);
}

double _num(Object? x) => (x as num).toDouble();

/// Restore repeats from tokens and remove only an empty system prefix closed by
/// repeatStart. Rests are events and keep their written measure.
int prepareScanRepeats(List<Map<String, dynamic>> written, List<PageReading> pages) {
  final dropped = <Map<String, dynamic>>{};
  for (var p = 0; p < pages.length; p++) {
    final page = pages[p];
    if (page.staffs.isEmpty) continue;
    final systems = layout([
      for (var k = 0; k < page.staffs.length; k++) BackStaff(page.staffs[k], k),
    ], Binary.of(page.image));
    for (var si = 0; si < systems.length; si++) {
      final system = systems[si];
      final parsed = splitMergedMeasures([
        for (final st in system.staves) tokensToMeasures(page.symbols[st.index]),
      ], system.bars.length);
      final emptyPrefix =
          parsed.isNotEmpty &&
          parsed.every((s) => s.measures.isNotEmpty && s.measures.first.isEmpty) &&
          system.staves.every((st) {
            final tokens = page.symbols[st.index];
            final firstBar = tokens.where((t) => isMeasureBarline(t.rhythm)).firstOrNull;
            if (firstBar?.rhythm != 'repeatStart') return true;
            return tokens
                .takeWhile((t) => !isMeasureBarline(t.rhythm))
                .every((t) => !t.rhythm.startsWith('note') && !t.rhythm.startsWith('rest'));
          }) &&
          // A double barline right after a new time signature closes the header the same way (온 땅의 주인 m41).
          parsed.any(
            (s) =>
                s.closingBarlines.isNotEmpty &&
                const {'repeatStart', 'doublebarline'}.contains(s.closingBarlines.first),
          );
      final repeatPrefix =
          emptyPrefix && parsed.any((s) => s.closingBarlines.isNotEmpty && s.closingBarlines.first == 'repeatStart');
      final measures = written.where((m) => m['page'] == p && m['system'] == si).toList();
      for (final m in measures) {
        final i = m['index'] as int;
        m['startRepeat'] = parsed.any((s) => s.openingRepeats.contains(i)) || (repeatPrefix && i == 1);
        m['endRepeat'] = parsed.any((s) => i < s.closingBarlines.length && s.closingBarlines[i] == 'repeatEnd');
        if (emptyPrefix && i == 0 && (m['notes'] as List).isEmpty) dropped.add(m);
      }
    }
  }
  written.removeWhere(dropped.contains);
  return dropped.length;
}

int? _denominator(String rhythm) {
  final sig = RegExp(r'^timeSignature[/_-](?:(\d+)/)?(\d+)$').firstMatch(rhythm);
  if (sig != null) return int.parse(sig[2]!);
  if (RegExp(r'^timeSignature[/_-](?:cut|cutTime|C/|allaBreve)$', caseSensitive: false).hasMatch(rhythm)) return 2;
  if (RegExp(r'^timeSignature[/_-](?:common|C)$', caseSensitive: false).hasMatch(rhythm)) return 4;
  return null;
}

// Not '§': OCR reads a dynamic f as one (넉넉히 p2, p5).
const _segnoChars = {'※', '𝄋'};

/// Adds flags, preserving notes and boxes after empty repeat prefixes are removed. Tempo locations are
/// zero-based written measure indexes, converted to performance ticks by scan_song.
List<Map<String, dynamic>> applyScanNavigation(
  List<Map<String, dynamic>> written,
  List<PageReading> pages,
  List<(double, double)> sizes,
  List<Map<String, dynamic>> observations,
) {
  prepareScanRepeats(written, pages);
  for (final m in written) {
    m.addAll({'volta': <int>[], 'segno': false, 'coda': false, 'toCoda': false, 'fine': false, 'jump': null});
  }
  final systems = <_System>[];
  for (var p = 0; p < pages.length; p++) {
    final page = pages[p];
    if (page.staffs.isEmpty) continue;
    final sy = sizes[p].$2 / page.image.height;
    final layoutPage = layout([
      for (var i = 0; i < page.staffs.length; i++) BackStaff(page.staffs[i], i),
    ], Binary.of(page.image));
    var previous = 0.0;
    for (var si = 0; si < layoutPage.length; si++) {
      final st = layoutPage[si].staves;
      systems.add(
        _System(p, previous, st.first.minY * sy, st.last.maxY * sy, st.first.unit * sy, [
          for (var i = 0; i < written.length; i++)
            if (written[i]['page'] == p && written[i]['system'] == si) i,
        ]),
      );
      previous = st.last.maxY * sy;
    }
  }
  _System? systemAt(int page, double y) =>
      systems.where((s) => s.page == page && y >= s.previousBottom && y <= s.bottom).firstOrNull;
  List<num> box(int i) => (written[i]['box'] as List).cast<num>();
  int? place(_System s, double x, double right, {bool start = false, bool end = false}) {
    if (s.measures.isEmpty) return null;
    if (start) return s.measures.where((i) => box(i)[0] <= x + s.sp).lastOrNull ?? s.measures.first;
    if (end) {
      final near = s.measures.reduce((a, b) => (box(a)[2] - right).abs() <= (box(b)[2] - right).abs() ? a : b);
      if ((box(near)[2] - right).abs() <= 3 * s.sp) return near;
    }
    return s.measures.where((i) => box(i)[0] <= x && x <= box(i)[2]).firstOrNull ??
        (x < box(s.measures.first)[0] ? s.measures.first : s.measures.last);
  }

  final denominators = <int, int>{};
  // The same, from time signatures that most of the system's staves read: one staff's misread
  // signature (넉넉히 p10: a /8 in 2/2) must not change the meter.
  final meters = <int, int>{};
  var denominator = 4, meter = 4;
  for (final s in systems) {
    final page = pages[s.page];
    final scale = sizes[s.page].$2 / page.image.height;
    final staff = page.staffs.where((st) => (st.minY * scale - s.top).abs() < s.sp).firstOrNull;
    if (staff != null) {
      final inSystem = [
        for (var k = 0; k < page.staffs.length; k++)
          if (page.staffs[k].minY * scale >= s.top - s.sp && page.staffs[k].maxY * scale <= s.bottom + s.sp)
            page.symbols[k],
      ];
      final symbols = page.symbols[page.staffs.indexOf(staff)];
      var local = 0;
      for (final token in symbols) {
        final d = _denominator(token.rhythm);
        if (d != null) {
          denominator = d;
          final reading = inSystem.where((other) => other.any((t) => _denominator(t.rhythm) == d)).length;
          if (2 * reading > inSystem.length) meter = d;
        }
        if (local < s.measures.length) {
          denominators[s.measures[local]] = denominator;
          meters[s.measures[local]] = meter;
        }
        if (isMeasureBarline(token.rhythm)) local++;
      }
    }
    for (final i in s.measures) {
      denominators.putIfAbsent(i, () => denominator);
      meters.putIfAbsent(i, () => meter);
    }
  }
  // The model reads a time signature's lower number only. With the measure's length it gives the
  // printed meter where lengths alone cannot: 6/8 and 3/4 last the same, but 6/8 is conducted in two.
  for (final MapEntry(key: i, value: d) in meters.entries) {
    final ticks = (written[i]['length'] as int) * d;
    if (ticks % 1920 != 0) continue;
    final n = ticks ~/ 1920;
    if (d == 8 ? n % 3 == 0 : d == 2 && (n == 2 || n == 3)) written[i]['time'] = [n, d];
  }
  final tempos = <Map<String, dynamic>>[];
  final texts = <_Text>[];
  final glyphs = <(int, Map, _System)>[];
  final brackets = <(Map, _System)>[];
  for (var p = 0; p < observations.length; p++) {
    final obs = observations[p];
    for (final g in (obs['navGlyphs'] as List? ?? const []).cast<Map>()) {
      final s = systemAt(p, _num(g['y']));
      if (s != null) glyphs.add((p, g, s));
    }
    // A segno too small or in a font the templates miss can still reach OCR, which reads it as
    // a reference mark (주님의 아파하심으로 p3: "※ Bm", the segno beside a chord name).
    for (final t in (obs['texts'] as List? ?? const []).cast<Map>()) {
      final text = (t['text'] as String).trim();
      if (!_segnoChars.contains(text.split(RegExp(r'\s+')).first) || RegExp(r'[가-힣]').hasMatch(text)) continue;
      final corners = (t['box'] as List).cast<List>();
      final top = corners.map((c) => _num(c[1])).reduce(math.min),
          bottom = corners.map((c) => _num(c[1])).reduce(math.max);
      final chars = (t['chars'] as List?)?.cast<List>();
      final x = chars != null && chars.isNotEmpty
          ? (_num(chars.first[0]) + _num(chars.first[1])) / 2
          : corners.map((c) => _num(c[0])).reduce(math.min) + (bottom - top) / 2;
      final g = {'kind': 'segno', 'score': .70, 'x': x, 'y': (top + bottom) / 2, 'ocr': true};
      final s = systemAt(p, g['y'] as double);
      if (s != null) glyphs.add((p, g, s));
    }
    for (final b in (obs['voltaLines'] as List? ?? const []).cast<Map>()) {
      final s = systemAt(p, _num(b['y']));
      if (s != null) brackets.add((b, s));
    }
    for (final t in (obs['texts'] as List? ?? const []).cast<Map>()) {
      final corners = (t['box'] as List).cast<List>();
      final left = corners.map((c) => _num(c[0])).reduce(math.min),
          right = corners.map((c) => _num(c[0])).reduce(math.max);
      final top = corners.map((c) => _num(c[1])).reduce(math.min),
          bottom = corners.map((c) => _num(c[1])).reduce(math.max);
      final s = systemAt(p, (top + bottom) / 2);
      if (s == null) {
        if ((t['text'] as String).contains('=')) t['tempoPlacement'] = {'rejected': 'noSystem'};
        continue;
      }
      final hasGlyph = glyphs.any(
        (g) =>
            g.$1 == p &&
            g.$2['kind'] == 'coda' &&
            _num(g.$2['x']) >= right - s.sp &&
            _num(g.$2['x']) <= right + 3 * s.sp &&
            _num(g.$2['score']) >= .75 &&
            _num(g.$2['y']) >= top - 3 * s.sp &&
            _num(g.$2['y']) <= bottom + 3 * s.sp,
      );
      final mark = parseNavigationText(t['text'] as String, codaGlyph: hasGlyph);
      final end = mark.jump != null || mark.toCoda || mark.fine;
      var mi = place(s, (left + right) / 2, right, start: mark.coda && !end, end: end);
      if (mi == null) continue;
      if (mark.toCoda && mark.jump == null) {
        // "⊕ (2nd time to Coda)" begun at a measure's opening barline, not ending at its closing
        // one, marks that barline: the jump follows the measure before.
        final opened = s.measures
            .where((i) => i > 0 && (box(i)[0] - left).abs() <= 2 * s.sp && (box(i)[2] - right).abs() > 2 * s.sp)
            .firstOrNull;
        if (opened != null) mi = opened - 1;
      }
      texts.add(_Text(mark, mi, left, right, top, bottom));
      final m = written[mi];
      if (mark.jump case final j?) m['jump'] = {'kind': j.kind.name, 'al': j.al.name};
      if (mark.toCoda) m['toCoda'] = true;
      if (mark.fine) m['fine'] = true;
      if (mark.coda && !end) m['coda'] = true;
      // Only the top staff group supplies tempo. A choir group ends before a large gap/piano.
      final staff = pages[p].staffs;
      final sy = sizes[p].$2 / pages[p].image.height;
      final inSystem = staff.where((st) => st.minY * sy >= s.top - s.sp && st.maxY * sy <= s.bottom + s.sp).toList();
      var groupBottom = inSystem.isEmpty ? s.top + 4 * s.sp : inSystem.first.maxY * sy;
      for (var k = 1; k < inSystem.length; k++) {
        if (inSystem[k].minY * sy - groupBottom > 6 * s.sp) break;
        groupBottom = inSystem[k].maxY * sy;
      }
      if ((top + bottom) / 2 > groupBottom) {
        if ((t['text'] as String).contains('='))
          t['tempoPlacement'] = {'rejected': 'belowTopStaffGroup', 'groupBottom': groupBottom};
        continue;
      }
      var groupLeft = left;
      if (mark.bpm != null || mark.tempoKind != null) {
        final line = <(double, double)>[];
        for (final other in (obs['texts'] as List).cast<Map>()) {
          final points = (other['box'] as List).cast<List>();
          if (points.isEmpty) continue;
          final baseline = points.map((c) => _num(c[1])).reduce(math.max);
          if ((baseline - bottom).abs() > .5 * s.sp) continue;
          line.add((points.map((c) => _num(c[0])).reduce(math.min), points.map((c) => _num(c[0])).reduce(math.max)));
        }
        line.sort((a, b) => b.$1.compareTo(a.$1));
        for (final (x0, x1) in line) {
          if (x0 < groupLeft && groupLeft - x1 < 2 * s.sp) groupLeft = x0;
        }
      }
      final tempoMi = place(s, groupLeft, right, start: true)!;
      if ((t['text'] as String).contains('='))
        t['tempoPlacement'] = {
          'measure': tempoMi + 1,
          'left': groupLeft,
          'staffSpace': s.sp,
          if (mark.bpm == null) 'rejected': 'invalidBpm',
        };
      if (mark.bpm != null) {
        final d = denominators[tempoMi] ?? 4;
        final fallback = d == 8 && t['tempoDotted'] != true ? 1.5 : (d == 2 ? 2.0 : 1.0);
        final quarters = (t['tempoNoteQuarters'] as num?)?.toDouble() ?? fallback;
        final dotted = t['tempoDotted'] == true ? 1.5 : 1.0;
        tempos.add({'measure': tempoMi, 'kind': TempoKind.metronome.name, 'bpm': mark.bpm! * quarters * dotted});
      } else if (mark.tempoKind case final kind?) {
        tempos.add({'measure': tempoMi, 'kind': kind.name});
      }
    }
  }
  final ds = [
    for (var i = 0; i < written.length; i++)
      if ((written[i]['jump'] as Map?)?['kind'] == 'ds') i,
  ];
  final segnos = <(int, double)>[];
  for (final (_, g, s) in glyphs) {
    final x = _num(g['x']), y = _num(g['y']);
    if (g['kind'] == 'coda' && _num(g['score']) >= .75 && g['toCoda'] == true) {
      final end = place(s, x, x, end: true);
      if (end != null) written[end]['toCoda'] = true;
      continue;
    }
    final mi = place(s, x, x, start: true);
    if (mi == null) continue;
    var score = _num(g['score']);
    if (g['kind'] == 'coda' && score >= .75) {
      final attached = texts.where(
        (t) =>
            (t.mark.jump != null || t.mark.toCoda) &&
            written[t.measure]['page'] == s.page &&
            x >= (t.mark.toCoda ? t.left : t.right) - s.sp &&
            x <= t.right + 3 * s.sp &&
            y >= t.top - 3 * s.sp &&
            y <= t.bottom + 3 * s.sp,
      );
      final followsJump = mi > 0 && written[mi - 1]['jump'] != null && (x - box(mi)[0]).abs() <= s.sp + 1e-6;
      if (attached.isEmpty || (followsJump && !attached.any((t) => t.mark.toCoda))) written[mi]['coda'] = true;
    }
    if (g['kind'] != 'segno' || ds.isEmpty) continue;
    if (glyphs.any(
      (other) =>
          !identical(other.$2, g) &&
          identical(other.$3, s) &&
          other.$2['kind'] == 'segno' &&
          (_num(other.$2['x']) - x).abs() <= s.sp &&
          (_num(other.$2['y']) - y).abs() > s.sp,
    ))
      score += .05;
    final obscured = (observations[s.page]['texts'] as List? ?? const []).cast<Map>().any((t) {
      if (RegExp(r'[a-zA-Z가-힣]').allMatches(t['text'] as String).length < 2) return false;
      final b = (t['box'] as List).cast<List>();
      return x >= b.map((p) => _num(p[0])).reduce(math.min) &&
          x <= b.map((p) => _num(p[0])).reduce(math.max) &&
          y >= b.map((p) => _num(p[1])).reduce(math.min) &&
          y <= b.map((p) => _num(p[1])).reduce(math.max);
    });
    if (score >= .70 || (score >= .40 && !obscured)) segnos.add((mi, score));
  }
  for (final (mi, score) in segnos) {
    if (score >= .70) written[mi]['segno'] = true;
  }
  for (final jump in ds) {
    if (!List.generate(jump + 1, (i) => i).any((i) => written[i]['segno'] == true) && segnos.isNotEmpty) {
      final best = segnos.reduce((a, b) => a.$2 >= b.$2 ? a : b);
      written[best.$1]['segno'] = true;
    }
  }
  // Volta brackets are only navigation when structurally adjacent to an end repeat.
  final firstEndings = <(Map, _System, int)>[];
  for (final (b, s) in brackets) {
    final x1 = _num(b['x1']);
    final end = s.measures
        .where(
          (i) =>
              written[i]['endRepeat'] == true &&
              ((box(i)[2] - x1).abs() <= s.sp ||
                  (box(i)[0] <= x1 && x1 <= box(i)[2] + s.sp) ||
                  (b['hookRight'] != true && (box(i)[0] - x1).abs() <= s.sp)),
        )
        .firstOrNull;
    if (end != null) firstEndings.add((b, s, end));
  }
  final endings = <Map, List<int>>{};
  for (final (b, s) in brackets) {
    final x0 = _num(b['x0']);
    final first = firstEndings.where((f) => identical(f.$1, b)).firstOrNull;
    final previousEnd = s.measures
        .where((i) => written[i]['endRepeat'] == true && (box(i)[2] - x0).abs() <= s.sp)
        .firstOrNull;
    final isSecond =
        previousEnd != null ||
        (s.measures.isNotEmpty &&
            s.measures.first > 0 &&
            written[s.measures.first - 1]['endRepeat'] == true &&
            (box(s.measures.first)[0] - x0).abs() <= s.sp);
    if (first == null && !isSecond) continue;
    final parsed = RegExp(r'[1-9]').allMatches('${b['label'] ?? ''}').map((m) => int.parse(m[0]!)).toSet().toList()
      ..sort();
    final numbers = parsed.isNotEmpty ? parsed : [first != null ? 1 : 2];
    endings[b] = numbers;
  }
  // An open bracket reaches the next system only when another line covers its first bar.
  for (var pass = 0; pass < brackets.length; pass++) {
    for (final (a, sa) in brackets) {
      if (a['hookRight'] == true || sa.measures.isEmpty || _num(a['x1']) < box(sa.measures.last)[2] - sa.sp) continue;
      final next = systems.indexOf(sa) + 1;
      if (next >= systems.length) continue;
      final sb = systems[next];
      if (sb.measures.isEmpty) continue;
      for (final (b, bs) in brackets) {
        if (!identical(sb, bs) ||
            _num(b['x0']) > box(sb.measures.first)[0] + sb.sp ||
            _num(b['x1']) < (box(sb.measures.first)[0] + box(sb.measures.first)[2]) / 2)
          continue;
        if (endings[a] != null) endings.putIfAbsent(b, () => endings[a]!);
        if (endings[b] != null) endings.putIfAbsent(a, () => endings[b]!);
      }
    }
  }
  for (final (b, s) in brackets) {
    final numbers = endings[b];
    if (numbers == null) continue;
    final adjacent = firstEndings.where((f) => identical(f.$1, b)).firstOrNull;
    final x0 = _num(b['x0']);
    // Open first endings can stop at the left edge of their terminal repeat bar.
    final x1 = adjacent == null ? _num(b['x1']) : math.max(_num(b['x1']), box(adjacent.$3)[2].toDouble());
    for (final i in s.measures) {
      final centre = (box(i)[0] + box(i)[2]) / 2;
      if (centre >= x0 && centre <= x1) written[i]['volta'] = numbers;
    }
  }
  final unique = <String, Map<String, dynamic>>{};
  for (final t in tempos) unique['${t['measure']}:${t['kind']}:${t['bpm']}'] = t;
  return unique.values.toList()..sort((a, b) => (a['measure'] as int).compareTo(b['measure'] as int));
}
