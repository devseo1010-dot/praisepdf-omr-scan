/// The back half of the scan pipeline, a port of raster.py from known staffs and symbols on:
/// per-page readings in, written measures, parts and the playable song JSON out. No Flutter and no
/// UI, so it runs in a background isolate.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:omr_core/lyric_links.dart';
import 'package:omr_core/scan_song.dart';

import '../types.dart';
import 'head_match.dart';
import 'labels.dart';
import 'agreeing_lifts.dart';
import 'align_onsets.dart';
import 'column_rhythm.dart';
import 'lyrics.dart';
import 'notation.dart';
import 'one_stem.dart';
import 'ottava.dart';
import 'page_layout.dart';
import 'parts.dart';
import 'ties.dart';
import 'py_num.dart';
import 'reread.dart';
import 'navigation.dart';

export 'labels.dart' show LabelBox, LabelStrip, StaffLabelOcr;
export 'reread.dart' show MeasureRereader, BlankingRereader, blankForReread, VariantReader, cropVariant, MeasureBeam;

class BackResult {
  /// raster.py's written.json and parts.json, as decoded JSON.
  final List<Map<String, dynamic>> written, parts;

  /// The song JSON the app loads.
  final String song;
  final int rereads, variantRepairs;
  final List<Map<String, dynamic>> tempoMarks;

  /// Per-page tie-check microseconds and unmapped staff/measure reasons (zero-based indices).
  final List<Map<String, dynamic>> tieChecks;
  const BackResult(
    this.written,
    this.parts,
    this.song,
    this.rereads, [
    this.variantRepairs = 0,
    this.tempoMarks = const [],
    this.tieChecks = const [],
  ]);
}

const _roleTB = {'T', 'B', 'TB'};

/// Builds a score from a PDF's pages. [pages] and [pageSizes] (points, width then height) are indexed
/// by 0-based PDF page; a page without music has no staffs. [pageImage] names the image the song
/// shows for a page.
Future<BackResult> runBack({
  required List<PageReading> pages,
  required List<(double, double)> pageSizes,
  required MeasureRereader rereader,
  required StaffLabelOcr ocr,
  required String title,
  required String Function(int page) pageImage,
  VariantReader? variants,
  MeasureBeam? beam,
  List<StaffSymbol> Function(int page, int staffIndex)? readClosedStaff,
  List<StaffSymbol> Function(int page, int staffIndex, GrayImage copy)? readOtherInk,

  /// The noteheads the segmentation saw on a page (nonzero pixels), when they were kept.
  GrayImage? Function(int page)? headMask,

  /// Disable post-port fixes (whole-rest votes, lift consistency, per-bar keys) for raster.py parity.
  bool matchPython = false,
  List<Map<String, dynamic>> navigationPages = const [],
}) async {
  final written = <MeasureRecord>[];
  final systems = <SystemRecord>[];
  final tieInputs = <(int, Binary, ScanStaff, int, int, List<TieMeasure>)>[];
  int? runningLength;
  final lastMusicPage = pages.lastIndexWhere((page) => page.staffs.isNotEmpty);
  var rereads = 0, variantRepairs = 0;
  final variantCache = <String, ParsedStaff>{};
  final layouts = [
    for (final page in pages)
      layout([for (var i = 0; i < page.staffs.length; i++) BackStaff(page.staffs[i], i)], Binary.of(page.image)),
  ];
  final keys = matchPython
      ? const <int?>[]
      : carriedKeys([
          for (final (pi, page) in layouts.indexed)
            for (final system in page) [for (final st in system.staves) tokensToMeasures(pages[pi].symbols[st.index])],
        ]);
  for (var pi = 0; pi < pages.length; pi++) {
    final reading = pages[pi];
    if (reading.staffs.isEmpty) continue;
    final image = reading.image;
    final seen = matchPython ? null : headMask?.call(pi);
    final (pageW, pageH) = pageSizes[pi];
    // Map the page image back to PDF points.
    final sx = pageW / image.width, sy = pageH / image.height;
    final binary = Binary.of(image);
    final pageSystems = layouts[pi];
    final labels = assignLabels(pageSystems, await ocr.read(pi, labelStrips(pageSystems, sx, sy)), sy);
    for (var si = 0; si < pageSystems.length; si++) {
      final PageSystem(staves: system, :left, bars: systemBars) = pageSystems[si];
      var bars = systemBars;
      var original = [for (final st in system) reading.symbols[st.index]];
      if (keys.elementAtOrNull(systems.length) case final key?) {
        original = [for (final symbols in original) withKeyFrom(symbols, 0, key)];
      }
      final ranges = [for (final symbols in original) measureRanges(symbols)];
      final meterChangeAt = matchPython ? const <int>{} : {for (final symbols in original) ...meterChanges(symbols)};
      var majorityKeys = systemMajorityKeys([for (final symbols in original) tokensToMeasures(symbols)]);
      if (!matchPython && majorityKeys.isNotEmpty && majorityKeys.last == null) {
        // Staves that read a key change differently (5 naturals and 2 sharps as 4 sharps and as 5, 내 주는 강한 성이요
        // m090) are settled by the signature the next system opens with.
        final next = si + 1 < pageSystems.length
            ? [for (final st in pageSystems[si + 1].staves) reading.symbols[st.index]]
            : const <List<StaffSymbol>>[];
        final key = systemMajorityKeys([for (final symbols in next) tokensToMeasures(symbols)]).firstOrNull;
        if (key != null) {
          final from = majorityKeys.lastIndexWhere((k) => k != null) + 1;
          original = [for (final symbols in original) withKeyFrom(symbols, from, key)];
          majorityKeys = systemMajorityKeys([for (final symbols in original) tokensToMeasures(symbols)]);
        }
      }
      final corrected = matchPython
          ? original
          : [for (final symbols in agreeingLifts(original)) consistentLifts(symbols, majorityKeys)];
      var parsed = [for (final symbols in corrected) tokensToMeasures(symbols)];
      final trimmed = matchPython ? null : dropCourtesyMeasure(parsed);
      if (trimmed != null) {
        if (bars.length > 1 && bars.length == parsed.map((s) => s.measures.length).reduce(math.max)) {
          bars = bars.sublist(0, bars.length - 1);
        }
        parsed = trimmed;
      }
      final perStaff = splitMergedMeasures(parsed, bars.length, repairMergedPickup: !matchPython);
      final closedStaves = <int, ParsedStaff>{};
      final unpitched = [for (final symbols in original) _unpitched(symbols)];
      final octaveDown = [
        for (var k = 0; k < system.length; k++)
          (perStaff[k].staffClef?.endsWith('_8vb') ?? false) ||
              treble8vb(system[k], binary) &&
                  clefAttrs(matchPython ? perStaff[k].clef : perStaff[k].staffClef).$1 == 'G',
      ];
      final braced = pianoStaves(system, binary, smooth: !matchPython);
      var piano = braced;
      var sung = false;
      var small = List.filled(system.length, false);
      if (!matchPython && pi < navigationPages.length) {
        final words = [for (var k = 0; k < system.length; k++) _wordsUnder(navigationPages[pi], system, k, sx, sy)];
        piano = sungPairs(piano, words);
        // A staff printed smaller than the system's others with no words under it is an instrument
        // (a duet's Primo, an obbligato cue): choirs print sung parts full size or give them words.
        final unit = npMedian([for (final s in system) s.unit]);
        small = [
          for (var k = 0; k < system.length; k++)
            !piano[k] &&
                system[k].unit < 0.85 * unit &&
                words[k] < 3 &&
                (labels[si][k].role == null || labels[si][k].role == 'PIANO'),
        ];
        piano = [for (var k = 0; k < system.length; k++) piano[k] || small[k]];
        sung = choirPair(words) || [for (var k = 0; k < piano.length; k++) braced[k] && !piano[k]].contains(true);
      }
      final choir = matchPython ? null : underBracket(system, binary, piano);
      final record = SystemRecord(
        [
          for (var k = 0; k < system.length; k++)
            staffDescriptor(
              perStaff[k],
              small[k] && labels[si][k].text.isEmpty ? const StaffLabel(instrumentLabel, null) : labels[si][k],
              piano[k],
              openingClef: !matchPython,
              inChoir: choir?[k],
            ),
        ],
        worded: pi < navigationPages.length ? _worded(navigationPages[pi], system, sx, sy) : null,
        sung: sung,
      );
      systems.add(record);
      final boxes = measureBoxes(left, bars, perStaff);
      final n = boxes.length;
      // Whether every measure read has its own box: as many barlines as measures, or the ones too many stand beside an
      // edge (a double barline, a line before the first measure: half the systems of 넉넉히) or with no note between.
      final edges = [left, for (final b in boxes) b.$2], near = 2.5 * npMedian([for (final s in system) s.unit]);
      bool headsBetween(double a, double b) =>
          system.any((s) => s.staff.noteHeads.any((h) => h.$1 > math.min(a, b) && h.$1 < math.max(a, b)));
      final boxed =
          n == bars.length ||
          !matchPython &&
              n < bars.length &&
              bars.every((x) => edges.any((e) => (e - x).abs() <= near || !headsBetween(e, x)));
      if (!matchPython && boxed) {
        final agreeing = [
          for (final s in perStaff)
            if (s.measures.length == n) s.measures,
        ];
        for (var k = 0; k < perStaff.length; k++) {
          if (perStaff[k].measures.length == n || agreeing.length < 2) continue;
          ParsedStaff parse(List<StaffSymbol> symbols) => tokensToMeasures(consistentLifts(symbols, majorityKeys));
          perStaff[k] = realignStaff(
            perStaff[k],
            [
              for (var i = 0; i < n; i++) npMedian([for (final m in agreeing) measureTotal(m[i])]).toInt(),
            ],
            majorityKeys,
            variants == null
                ? const []
                : Iterable.generate(
                    VariantReader.count,
                    (v) => variantCache['$pi:${system[k].index}:$v'] ??= parse(
                      variants.readVariant(pi, system[k].index, reading.staffs, image, v),
                    ),
                  ),
            (i) {
              final key = i < majorityKeys.length ? majorityKeys[i] : null;
              final (x0, x1) = boxes[i];
              final symbols = rereader.read(pi, system[k].index, reading.staffs, image, x0, x1, key: key ?? 0);
              return parse(key == null ? symbols : withKeyFrom(symbols, 0, key, kept: plainPitches(corrected[k], i)));
            },
          );
        }
      }
      final displayBoxes = matchPython
          ? boxes
          : measureBoxes(left, displayBarlines(pageSystems[si], binary), perStaff, measureCount: n);
      // 8va/8vb printed as text: homr gave no octaveShift token for it (s55's duet Primo).
      final ottavas = matchPython || n == 0 || pi >= navigationPages.length
          ? const <OttavaSpan>[]
          : ottavaSpans(
              navigationPages[pi],
              system,
              image,
              sx,
              sy,
              displayBoxes.map((b) => b.$1).reduce(math.min) * sx,
              displayBoxes.map((b) => b.$2).reduce(math.max) * sx,
              [for (final symbols in original) symbols.any((s) => s.rhythm.startsWith('octaveShift'))],
              staves: reading.staffs,
            );
      final tieMeasures = [for (var k = 0; k < system.length; k++) <TieMeasure>[]];
      for (var k = 0; k < system.length; k++) {
        tieInputs.add((pi, binary, system[k].staff, si, system[k].index, tieMeasures[k]));
      }
      final unit = npMedian([for (final s in system) s.unit]);
      for (var mi = 0; mi < n; mi++) {
        final (x0, x1) = boxes[mi];
        final (displayX0, displayX1) = displayBoxes[mi];
        var notes = <NoteOut>[];
        final attrs = <int, (String, int, int, int)>{};
        final lengths = <int>[];
        final groups = <int, List<NoteGroup>>{};
        final totals = <int, int>{};
        final placedAnew = <int>{}; // staves whose notes are no longer what [perStaff] read
        void take(int k, List<NoteOut> ns, {bool replace = true}) {
          for (final note in ns) {
            note.staff = k;
          }
          notes = [if (replace) ...notes.where((note) => note.staff != k) else ...notes, ...ns];
        }

        for (var k = 0; k < perStaff.length; k++) {
          final (sign, line, _) = clefAttrs(matchPython ? perStaff[k].clef : perStaff[k].clefAt(mi));
          attrs[k] = (sign, line, octaveDown[k] ? -1 : 0, (matchPython ? perStaff[k].key : perStaff[k].keyAt(mi)) ?? 0);
          if (mi < perStaff[k].measures.length) {
            if (!matchPython && mixedChord(perStaff[k].measures[mi])) {
              final fixed = oneLengthPerStem(
                perStaff[k].measures[mi],
                headColumns(system[k].staff, x0, x1, 1),
                system[k].staff,
                sign,
                line,
                image,
                binary,
              );
              if (fixed != null) perStaff[k].measures[mi] = fixed;
            }
            final (ns, t, g) = eventsToNotes(perStaff[k].measures[mi]);
            groups[k] = g;
            // A whole rest alone fills a measure of any length: it says nothing about the length and needs no repair.
            final rest = !matchPython && _restsThrough(perStaff[k].measures[mi]);
            totals[k] = rest ? 0 : t;
            if (t != 0 && !rest) lengths.add(t);
            take(k, ns, replace: false);
          }
        }
        final length = chooseMeasureLength(
          lengths,
          runningLength,
          meterChange: meterChangeAt.contains(mi),
          matchPython: matchPython,
          followingLengths: matchPython ? const [] : _followingLengths(perStaff, mi + 1, n),
          boundaryFollowingLengths: !matchPython && (written.isEmpty || meterChangeAt.contains(mi))
              ? _followingScoreLengths(pages, pi, si, pageSystems)
              : const [],
          boundaryStaffEvents:
              !matchPython && (written.isEmpty || (pi == lastMusicPage && si == pageSystems.length - 1 && mi == n - 1))
              ? [
                  for (final staff in perStaff)
                    if (mi < staff.measures.length) staff.measures[mi],
                ]
              : const [],
        );
        // Only a pickup (first or last measure) may squeeze an unmarked tuplet: elsewhere an
        // overfull staff is more often a misread voice or duration than a tuplet (judged sets).
        final boundary = written.isEmpty || (pi == lastMusicPage && si == pageSystems.length - 1 && mi == n - 1);
        runningLength = length;
        final rawTotals = [
          for (final s in perStaff)
            if (mi < s.measures.length) measureTotal(s.measures[mi]),
        ];
        for (var k = 0; k < perStaff.length; k++) {
          if (mi < perStaff[k].measures.length && (totals[k] ?? 0) > length) {
            if (!matchPython && boundary) {
              final compressed = compressUnmarkedTuplet(perStaff[k].measures[mi], length);
              if (compressed != null) {
                perStaff[k].measures[mi] = compressed;
              }
            }
            final (ns, _, g) = eventsToNotes(perStaff[k].measures[mi], length, !matchPython);
            groups[k] = g;
            take(k, ns);
          }
        }
        List<StaffSymbol> readAlone(int k, {double? from, double? to}) {
          final key = matchPython ? null : attrs[k]!.$4;
          final symbols = rereader.read(pi, system[k].index, reading.staffs, image, from ?? x0, to ?? x1, key: key);
          return key == null ? symbols : withKeyFrom(symbols, 0, key, kept: plainPitches(corrected[k], mi));
        }

        // The measure as read with its neighbour on each side, for one that comes to nothing by itself.
        Iterable<List<Ev>> readBeside(int k) =>
            [
              if (mi + 1 < boxes.length) (() => readAlone(k, to: boxes[mi + 1].$2), 0),
              if (mi > 0) (() => readAlone(k, from: boxes[mi - 1].$1), 1),
            ].map((r) {
              final pair = [
                for (final m in tokensToMeasures(r.$1()).measures)
                  if (m.isNotEmpty) m,
              ];
              if (pair.length == 1) pair.replaceRange(0, 1, splitInTwo(pair.single, length));
              return pair.length == 2 && measureTotal(pair[r.$2]) == length ? pair[r.$2] : null;
            }).nonNulls;
        HeadMatch? headsOf(int k) {
          if (seen == null) return null;
          final (sign, line, _, _) = attrs[k]!;
          final (above, below) = _reach(reading.staffs, system[k].staff);
          return HeadMatch(seen, system[k].staff, above, below, x0, x1, sign, line, page: image);
        }

        StaffColumns columnsOf(int k) =>
            (events: perStaff[k].measures[mi], columns: headColumns(system[k].staff, x0, x1, 1 / unit));
        for (var k = 0; k < perStaff.length; k++) {
          final measures = perStaff[k].measures;
          final others = <List<(double, int, int)>>[
            if (!matchPython && boxed)
              for (var j = 0; j < system.length; j++)
                if (j != k && mi < perStaff[j].measures.length && (totals[j] ?? 0) != 0)
                  columnTicks(columnsOf(j), length) ?? const [],
          ];
          // A measure whose lengths do not add up is settled by the other staves' columns, unless a better reading of it
          // turns up below that they agree with.
          final placed =
              !matchPython &&
                  boxed &&
                  mi < measures.length &&
                  (totals[k] ?? 0) != 0 &&
                  measureTotal(measures[mi]) != length
              ? rhythmFromColumns(
                  columnsOf(k),
                  length,
                  others,
                  hollow: (c, note) {
                    final (sign, line, _, _) = attrs[k]!;
                    final x = headColumns(system[k].staff, x0, x1, 1)[c];
                    // A half read as such is shortened only under a head without a light spot.
                    final read = note.duration >= 960;
                    final ink = headInk(image, system[k].staff, sign, line, x, note.writtenStep, closed: !read) ?? 0;
                    return ink < (read ? 0.95 : 0.8);
                  },
                )
              : null;
          repairs:
          {
            // The measure in the staff's other readings: alone, then each variant it adds up in.
            Iterable<List<Ev>> otherReadings() => [
              () => _reread(readAlone(k), length),
              if (variants != null && measures.length == n && ranges[k].length == n)
                for (var v = 0; v < VariantReader.count; v++)
                  () {
                    final alt = (variantCache['$pi:${system[k].index}:$v'] ??= tokensToMeasures(
                      variants.readVariant(pi, system[k].index, reading.staffs, image, v),
                    )).measures;
                    return alt.length == n && measureTotal(alt[mi]) == length ? alt[mi] : null;
                  },
            ].map((read) => read()).nonNulls;
            // Nothing read: the staff is silent whatever the rests add up to (주의 손에 m041), unless noteheads were seen
            // there. Then a long or blurred staff blanked the measure out, and it is read alone.
            if (!matchPython && mi < measures.length && measures[mi].every((e) => e.pitch == null)) {
              final columns = headColumns(system[k].staff, x0, x1, 1).length;
              final events = !boxed || columns == 0
                  ? null
                  : otherReadings()
                        .take(mi < ranges[k].length && unpitched[k].contains(mi) ? 1 + VariantReader.count : 1)
                        .followedBy(readBeside(k))
                        .where(
                          (e) =>
                              _notes(e) > 0 &&
                              (_onsets(e) - columns).abs() <= (columns == 1 ? 0 : math.max(1, 0.3 * columns)),
                        )
                        .firstOrNull;
              if (events != null) {
                measures[mi] = events;
                final (ns, _, g) = eventsToNotes(events);
                groups[k] = g;
                take(k, ns);
                rereads++;
              }
              break repairs;
            }
            // A note read without its pitch is dropped: look for it in another reading (나는 크리스챤 m029).
            if (!matchPython && boxed && measures.length == n && ranges[k].length == n && unpitched[k].contains(mi)) {
              // The head it belongs to was seen too: a copy can put a note where there is none (넉넉히 m101).
              final match = headsOf(k), least = match?.fit(measures[mi], length) ?? 0;
              final more = otherReadings()
                  .where((e) => _onsets(e) >= _onsets(measures[mi]) && _notes(e) > _notes(measures[mi]))
                  .where((e) => match == null || (match.fit(e, length) ?? 0) > least)
                  .firstOrNull;
              if (more != null) {
                measures[mi] = more;
                final (ns, _, g) = eventsToNotes(more);
                groups[k] = g;
                take(k, ns);
                rereads++;
                break repairs;
              }
            }
            if (!matchPython && readClosedStaff != null && boxed && measures.length == n && ranges[k].length == n) {
              final repair = retryStippledMeasure(measures[mi], totals[k] ?? 0, length, () {
                final alternate = closedStaves.putIfAbsent(
                  k,
                  () => tokensToMeasures(readClosedStaff(pi, system[k].index)),
                );
                return alternate.measures.length == n ? alternate.measures[mi] : null;
              });
              if (repair != null) {
                final (ns, _, g) = eventsToNotes(repair);
                groups[k] = g;
                take(k, ns);
                placedAnew.add(k);
                break repairs;
              }
            }
            if (beam != null &&
                boxed &&
                mi < measures.length &&
                mi < ranges[k].length &&
                canBeamMeasure(measures[mi], length, rawTotals, ranges[k].length, n)) {
              final replacement = beam.decodeMeasure(
                pi,
                system[k].index,
                measurePrefix(original[k], ranges[k], mi),
                length,
              );
              if (replacement != null) {
                final parsed = tokensToMeasures(replacement).measures;
                if (parsed.length == 1 && measureTotal(parsed.single) == length) {
                  measures[mi] = parsed.single;
                  final (ns, _, g) = eventsToNotes(parsed.single);
                  groups[k] = g;
                  take(k, ns);
                }
              }
            }
            if (mi < measures.length &&
                (totals[k] ?? 0) != 0 &&
                eventsToNotes(measures[mi], length).$2 != length &&
                variants != null) {
              final pick = _vote(
                [
                  for (var v = 0; v < VariantReader.count; v++)
                    () {
                      final alt = (variantCache['$pi:${system[k].index}:$v'] ??= tokensToMeasures(
                        variants.readVariant(pi, system[k].index, reading.staffs, image, v),
                      )).measures;
                      return alt.length == measures.length ? alt[mi] : null;
                    }(),
                ],
                length,
                measures[mi],
              );
              if (pick != null) {
                measures[mi] = pick;
                final (ns, _, g) = eventsToNotes(pick);
                groups[k] = g;
                take(k, ns);
                variantRepairs++;
              }
            }
            if (mi < measures.length && (totals[k] ?? 0) != 0 && eventsToNotes(measures[mi], length).$2 != length) {
              final events = _reread(readAlone(k), length);
              // A blanked measure can come back as one long note that fills the bar: keep a re-read
              // only if it has about as many onsets, and notes in them, as the first reading.
              if (events != null &&
                  _onsets(events) >= 0.7 * _onsets(measures[mi]) &&
                  _notes(events) >= 0.7 * _notes(measures[mi])) {
                measures[mi] = events;
                final (ns, _, g) = eventsToNotes(events);
                groups[k] = g;
                take(k, ns);
                rereads++;
              }
            }
          }
          if (placed != null && !agreesWithColumns(columnsOf(k), length, others)) {
            groups[k] = placed.$2;
            take(k, placed.$1);
            placedAnew.add(k);
          }
        }
        if (seen != null && boxed) {
          for (var k = 0; k < perStaff.length; k++) {
            final measures = perStaff[k].measures;
            if (mi >= measures.length || (totals[k] ?? 0) == 0 || placedAnew.contains(k)) continue;
            if (measures.length == n && perStaff[k].clefAt(mi) != perStaff[k].clefAt(math.min(mi + 1, n - 1))) continue;
            final match = headsOf(k)!;
            final readings = [for (final s in perStaff) mi < s.measures.length ? s.measures[mi] : null];
            final columns = [for (final s in system) headColumns(s.staff, x0, x1, 1 / unit)];
            int cost(List<Ev> events) => outOfLine(k, events, length, readings, columns);
            final least = cost(measures[mi]);
            // Copies of this measure alone, each read in a moment, where a copy of the whole staff takes seconds.
            final key = attrs[k]!.$4;
            late final copy = measureAlone(reading.staffs[system[k].index], image, x0, x1, key);
            final pick =
                readingOnHeads(
                  match,
                  measures[mi],
                  length,
                  [
                    () => readAlone(k),
                    if (readOtherInk != null) () => readOtherInk(pi, system[k].index, copy),
                    if (variants != null)
                      for (var v = 0; v < VariantReader.count; v++)
                        () => variants.readVariant(pi, system[k].index, reading.staffs, copy, v),
                  ].map(
                    (read) => tokensToMeasures(withKeyFrom(read(), 0, key, kept: plainPitches(corrected[k], mi)))
                        .measures
                        .fold<List<Ev>>(const [], (most, m) => most.isEmpty || _notes(m) > _notes(most) ? m : most),
                  ),
                  accept: (o) => cost(o) <= least,
                ) ??
                withHeadsSeen(
                  match,
                  measures[mi],
                  length,
                  key,
                  unpitched: measures.length == n && unpitched[k].contains(mi),
                );
            if (pick == null) continue;
            measures[mi] = pick;
            final (ns, _, g) = eventsToNotes(pick, length);
            groups[k] = g;
            take(k, ns);
            variantRepairs++;
          }
        }
        for (final note in notes) {
          if (octaveDown[note.staff]) note.pitch -= 12;
        }
        notes = [
          for (final note in notes)
            if (note.start < length) note,
        ];
        for (final note in notes) {
          if (note.duration > length - note.start) note.duration = length - note.start;
        }
        if (ottavas.isNotEmpty) applyOttava(ottavas, notes, system, displayX0 * sx, displayX1 * sx, sx, length);
        final measure = MeasureRecord(
          pi,
          si,
          mi,
          [displayX0 * sx, (system.first.minY - 4.5 * unit) * sy, displayX1 * sx, (system.last.maxY + 5 * unit) * sy],
          [pageW, pageH],
          [for (var i = 0; i < system.length; i++) i],
          attrs,
          piano,
          length,
          notes,
          {
            for (final e in groups.entries)
              e.key: [
                for (final (start, group) in e.value)
                  if (start < length) group,
              ],
          },
          [for (final s in perStaff) s.measures.length],
          n,
          totals,
        );
        if (!matchPython) {
          measure.headColumns = {for (var k = 0; k < system.length; k++) k: headColumns(system[k].staff, x0, x1, sx)};
        }
        if (!matchPython) measure.staffSpans = staffLineSpans([for (final staff in system) staff.staff], sy);
        measure.letters = !matchPython;
        for (var k = 0; k < system.length; k++) {
          final (sign, line, _, _) = attrs[k]!;
          tieMeasures[k].add(TieMeasure(mi, x0, x1, sign, line, measure.groups[k] ?? []));
        }
        measure.startRepeat = perStaff.any((s) => s.openingRepeats.contains(mi));
        measure.endRepeat = perStaff.any((s) => mi < s.closingBarlines.length && s.closingBarlines[mi] == 'repeatEnd');
        written.add(measure);
        record.measures.add(measure);
      }
    }
  }
  final parts = globalParts(systems, harmonizePiano: !matchPython, evidenceFirst: !matchPython);
  final sections = matchPython
      ? const <MeasureRecord, List<int>>{}
      : sectionMappings(systems, parts, _pageTexts(navigationPages));
  _applyParts(systems, parts, sections, voiceTies: !matchPython);
  if (!matchPython) {
    // Lyric strips are read sharp, Korean only, from every band that has Hangul; the page's own
    // reading comes after them and fills syllables the strips dropped (strips first win a tie).
    // Together: 넉넉히 19.5% → 16.4%, six bench songs 2.7% → 2.3% syllable errors (2026-11-16).
    attachScanLyrics(written, (page) {
      if (page >= navigationPages.length) return const [];
      return [
        ...((navigationPages[page]['lyricTexts'] as List?) ?? const []).cast<Map>(),
        ...((navigationPages[page]['texts'] as List?) ?? const []).cast<Map>(),
      ];
    });
    wordlessInstruments(written, parts);
    final shifts = onsetShifts(written);
    if (const String.fromEnvironment('ALIGN_DEBUG').isNotEmpty) {
      for (final s in shifts) {
        print('AO $s');
      }
    }
    applyOnsetShifts(written, shifts);
    cutHeldVocalNotes(written);
  }
  final tieChecks = <Map<String, dynamic>>[];
  final decisions = <NoteOut, bool>{};
  final empty = <NoteOut>{}, drawn = <NoteOut>{};
  for (var pi = 0; pi < pages.length; pi++) {
    final clock = Stopwatch()..start();
    final unmapped = <Map<String, dynamic>>[];
    for (final (page, binary, staff, system, index, measures) in tieInputs) {
      if (page != pi) continue;
      final check = checkStaffTies(binary, staff, measures);
      decisions.addAll(check.decisions);
      empty.addAll(check.empty);
      drawn.addAll(check.drawn);
      for (final entry in check.unmapped.entries) {
        unmapped.add({'system': system, 'staff': index, 'measure': entry.key, 'reason': entry.value});
      }
    }
    clock.stop();
    tieChecks.add({'page': pi, 'microseconds': clock.elapsedMicroseconds, 'unmapped': unmapped});
  }
  // Apply together so rejecting one pitch cannot change another pitch's legacy candidate.
  // Off until it changes no measure the judges found right (c8: 3 fixed, 4 right ones changed).
  if (const bool.fromEnvironment('IMAGE_TIES')) decisions.forEach((note, tie) => note.tie = tie);
  // Slurs of a chord read as ties: dropped on their own (2026-11-27: 15 wrong ties in s11 s12 s25, no right one).
  if (!matchPython) {
    for (final note in empty) note.tie = false;
    for (final note in drawn) note.tie = true;
  }
  if (!matchPython) tiedPitchesAcrossBarlines(written);
  final writtenJson = [for (final m in written) m.toJson()];
  final partsJson = [
    for (final p in parts) <String, dynamic>{'name': p.name, 'role': p.role, 'piano': p.piano},
  ];
  if (!matchPython) lowerTrebleOctave(writtenJson, partsJson);
  final List<Map<String, dynamic>> tempoMarks;
  if (matchPython) {
    for (final m in writtenJson) {
      m.remove('startRepeat');
      m.remove('endRepeat');
    }
    tempoMarks = [];
  } else {
    tempoMarks = applyScanNavigation(writtenJson, pages, pageSizes, navigationPages);
    markLyricsApart(writtenJson, partsJson);
  }
  final song = jsonEncode(
    scanSongJson(writtenJson, partsJson, title: title, pageImage: pageImage, tempoMarks: tempoMarks),
  );
  return BackResult(writtenJson, partsJson, song, rereads, variantRepairs, tempoMarks, tieChecks);
}

/// One singer cannot hold a note and also sing the next chord: on a vocal staff, a chord whose next
/// onset has at least as many notes holds none of them past that onset, when one of them already ends
/// there (s08 m019/m038/m091/m111: scan quarters read as halves). Piano chords hold notes under moving
/// voices, so piano staves are left alone.
void cutHeldVocalNotes(List<MeasureRecord> written) {
  for (final m in written) {
    for (final staff in m.staves) {
      if (staff < m.piano.length && m.piano[staff]) continue;
      final byStart = <int, List<NoteOut>>{};
      for (final n in m.notes) {
        if (n.staff == staff) byStart.putIfAbsent(n.start, () => []).add(n);
      }
      final starts = byStart.keys.toList()..sort();
      for (var i = 0; i + 1 < starts.length; i++) {
        final chord = byStart[starts[i]]!;
        final step = starts[i + 1] - starts[i];
        if (chord.length < 2 || byStart[starts[i + 1]]!.length < chord.length) continue;
        if (!chord.any((n) => n.duration == step)) continue;
        for (final n in chord) {
          if (n.duration > step && !n.tie) n.duration = step;
        }
      }
    }
  }
}

/// Majority vote over the first reading and the variants' readings of one staff measure. Readings that add up
/// to [length] exactly are preferred when any does; among them the commonest note set wins, the first reading on
/// a tie. Returns null to keep the first reading. A reading with far fewer onsets than the first is not trusted.
List<Ev>? _vote(List<List<Ev>?> candidates, int length, List<Ev> first) {
  String key(List<Ev> c) => [for (final n in eventsToNotes(c).$1) '${n.pitch}/${n.start}/${n.duration}'].join(',');
  bool fits(List<Ev> c) => measureTotal(c) == length && c.any((e) => !e.isChord && e.pitch != null);
  final all = [
    first,
    for (final c in candidates)
      if (c != null && _onsets(c) >= 0.7 * _onsets(first)) c,
  ];
  final pool = all.where(fits).toList();
  if (pool.isEmpty) return null;
  final votes = <String, int>{};
  for (final c in pool) {
    votes.update(key(c), (n) => n + 1, ifAbsent: () => 1);
  }
  final top = votes.values.reduce((a, b) => a > b ? a : b);
  final firstKey = key(first);
  if (votes[firstKey] == top) return null;
  return pool.firstWhere((c) => votes[key(c)] == top);
}

/// Chooses the staff plurality, breaking ties by the previous length, then the
/// first unambiguous following measure in the same system, then the median. With no printed
/// time signature, a staff reading the previous length beats staves that all overfill it.
int chooseMeasureLength(
  List<int> lengths,
  int? runningLength, {
  bool meterChange = false,
  bool matchPython = false,
  Iterable<List<int>> followingLengths = const [],
  List<List<Ev>> boundaryStaffEvents = const [],
  Iterable<List<int>> boundaryFollowingLengths = const [],
}) {
  if (boundaryStaffEvents.isNotEmpty && lengths.isNotEmpty) {
    int? fullLength = runningLength;
    for (final following in followingLengths.followedBy(boundaryFollowingLengths)) {
      final next = _lengthCandidates(following);
      if (next.length == 1) {
        fullLength = next.single;
        break;
      }
    }
    if (fullLength != null && lengths.every((t) => t < fullLength!)) {
      final plain = [
        for (final events in boundaryStaffEvents)
          if (events.isNotEmpty &&
              !_wholeMeasureRest(events) &&
              !events.any((e) => e.isChord) &&
              events.every((e) => _plainDuration(e.dur)) &&
              (events.length == 1 || measureTotal(events) % 240 == 0))
            measureTotal(events),
      ];
      if (plain.isNotEmpty) {
        final grid = plain.where((t) => t % 240 == 0).toList();
        final candidates = grid.isNotEmpty ? grid : plain;
        return candidates.reduce((a, b) => a < b ? a : b);
      }
    }
  }
  final candidates = _lengthCandidates(lengths);
  if (candidates.isEmpty) return runningLength ?? 1920;
  if (meterChange && candidates.length > 1) {
    // A printed time signature ends the running length; staves that disagree in its first
    // measure take the length the next measure agrees on (주님의 아파하심으로 m62: a 6/8 bar
    // after 4/4, its vocal chord read as a whole note).
    final next = followingLengths
        .followedBy(boundaryFollowingLengths)
        .map(_lengthCandidates)
        .where((c) => c.isNotEmpty)
        .firstOrNull;
    if (next != null && next.length == 1) return next.single;
  }
  // No printed time signature, so the meter goes on: when a staff reads exactly the running length
  // and the others overfill it, they misread a duration (만백성 m18: two staves read a quarter as a
  // half, 2400 and 2880, while the bass reads 1920). Python had no such rule.
  if (!matchPython &&
      !meterChange &&
      runningLength != null &&
      lengths.contains(runningLength) &&
      candidates.every((t) => t > runningLength)) {
    return runningLength;
  }
  // Every staff overfills it, each by a different amount: misread durations, not an unmarked meter
  // (만백성 m100: 2880, 2400, 2400, 2640 over 4/4 became 5/4 by plurality).
  if (!matchPython &&
      !meterChange &&
      runningLength != null &&
      lengths.length > 2 &&
      lengths.every((t) => t > runningLength) &&
      lengths.toSet().length > 2) {
    return runningLength;
  }
  if (candidates.contains(runningLength)) return runningLength!;
  if (candidates.length > 1) {
    // The opening measure may also look on to the next system: the median of two readings is a
    // length no staff read.
    for (final lengths in followingLengths.followedBy(boundaryFollowingLengths)) {
      final next = _lengthCandidates(lengths);
      if (next.length != 1) continue;
      if (candidates.contains(next.single)) return next.single;
      // Staves that each overfill the running length by a different amount, with the next measure
      // back at it, misread a second voice; the median of their overflows is no time signature.
      if (next.single == runningLength && candidates.every((t) => t > runningLength!)) return runningLength!;
      break;
    }
  }
  return npMedian(candidates).toInt();
}

// A one-measure opening system still needs the next system's full-bar evidence.
Iterable<List<int>> _followingScoreLengths(
  List<PageReading> pages,
  int page,
  int system,
  List<PageSystem> currentSystems,
) sync* {
  for (var pi = page; pi < pages.length; pi++) {
    final reading = pages[pi];
    if (reading.staffs.isEmpty) continue;
    final systems = pi == page
        ? currentSystems
        : layout([
            for (var k = 0; k < reading.staffs.length; k++) BackStaff(reading.staffs[k], k),
          ], Binary.of(reading.image));
    for (var si = pi == page ? system + 1 : 0; si < systems.length; si++) {
      final next = systems[si];
      final parsed = splitMergedMeasures(
        [for (final staff in next.staves) tokensToMeasures(reading.symbols[staff.index])],
        next.bars.length,
        repairMergedPickup: true,
      );
      yield* _followingLengths(parsed, 0, measureBoxes(next.left, next.bars, parsed).length);
    }
  }
}

bool _plainDuration(int ticks) => const {
  30,
  60,
  120,
  240,
  480,
  960,
  1920,
  3840,
  45,
  90,
  180,
  360,
  720,
  1440,
  2880,
  105,
  210,
  420,
  840,
  1680,
  3360,
}.contains(ticks);

/// Compress one maximal run only when its equal integer durations exactly fill
/// the chosen measure. Ambiguous runs and chord members retain overlap repair.
List<Ev>? compressUnmarkedTuplet(List<Ev> events, int length) {
  final chordMembers = <int>{
    for (var i = 0; i < events.length; i++)
      if (events[i].isChord) ...[i - 1, i, i + 1],
  };
  final overflow = measureTotal(events) - length;
  if (overflow <= 0) return null;
  final fits = <List<Ev>>[];
  for (var i = 0; i < events.length;) {
    final first = events[i];
    if (chordMembers.contains(i) ||
        first.pitch == null ||
        first.dur <= 0 ||
        first.dur > 240 ||
        !_plainDuration(first.dur)) {
      i++;
      continue;
    }
    var end = i + 1;
    while (end < events.length &&
        !chordMembers.contains(end) &&
        events[end].pitch != null &&
        events[end].dur == first.dur) {
      end++;
    }
    final count = end - i;
    final span = count * first.dur - overflow;
    if (const {3, 5, 6, 7}.contains(count) && span > 0 && span % count == 0) {
      final ticks = span ~/ count;
      fits.add([
        for (var j = 0; j < events.length; j++)
          if (j >= i && j < end) events[j].withDur(ticks) else events[j],
      ]);
    }
    i = end;
  }
  return fits.length == 1 ? fits.single : null;
}

Iterable<List<int>> _followingLengths(List<ParsedStaff> perStaff, int start, int end) sync* {
  for (var mi = start; mi < end; mi++) {
    final lengths = <int>[];
    for (final staff in perStaff) {
      if (mi >= staff.measures.length) continue;
      final events = staff.measures[mi];
      if (_wholeMeasureRest(events)) continue;
      final total = measureTotal(events);
      if (total != 0) lengths.add(total);
    }
    yield lengths;
  }
}

List<int> _lengthCandidates(List<int> lengths) {
  final counts = <int, int>{};
  for (final t in lengths) {
    counts.update(t, (c) => c + 1, ifAbsent: () => 1);
  }
  if (counts.isEmpty) return [];
  final votes = counts.values.reduce((a, b) => a > b ? a : b);
  return [
    for (final e in counts.entries)
      if (e.value == votes) e.key,
  ];
}

bool _wholeMeasureRest(List<Ev> events) => events.length == 1 && events.first.pitch == null && events.first.dur == 1920;

/// A lone rest as long as half a whole note or more: the rest of a silent measure, whatever length the reader gave it
/// (만백성 m080: two resting staves read as dotted-half rests beside ten eighths of 5/4).
bool _restsThrough(List<Ev> events) => events.length == 1 && events.first.pitch == null && events.first.dur >= 960;

/// The measures of a staff with a note whose pitch the reader left blank.
Set<int> _unpitched(List<StaffSymbol> symbols) => {
  for (final (i, (start, end)) in measureRanges(symbols).indexed)
    if (symbols.sublist(start, end).any((s) => s.rhythm.startsWith('note') && s.pitch == '_')) i,
};

int _notes(List<Ev> events) => events.where((e) => e.pitch != null).length;

/// Two measures of [length] read without the barline between them, or [events] as they are when they do not part there.
List<List<Ev>> splitInTwo(List<Ev> events, int length) {
  for (var i = 1; i < events.length; i++) {
    if (events[i].isChord || events[i - 1].isChord) continue;
    final first = events.sublist(0, i), second = events.sublist(i);
    if (measureTotal(first) == length && measureTotal(second) == length) return [first, second];
  }
  return [events];
}

int _onsets(List<Ev> events) => {for (final n in eventsToNotes(events).$1) n.start}.length;

/// Returns the events when the new reading fills the measure exactly, else null.
List<Ev>? _reread(List<StaffSymbol> symbols, int length) {
  final fits = [
    for (final m in tokensToMeasures(symbols).measures)
      if (measureTotal(m) == length && m.any((e) => !e.isChord && e.pitch != null)) m,
  ];
  return fits.length == 1 ? fits.last : null;
}

/// Global staff numbers, tenor clef shifts and ties, which need the whole score.
/// The page texts navigation read ('texts'), with each box's left, top and bottom.
List<PageText> _pageTexts(List<Map<String, dynamic>> navigationPages) => [
  for (var page = 0; page < navigationPages.length; page++)
    for (final t in ((navigationPages[page]['texts'] as List?) ?? const []).cast<Map>())
      if ((t['box'] as List?)?.isNotEmpty ?? false)
        () {
          final box = [for (final p in t['box'] as List) (p as List).cast<num>()];
          return (
            page: page,
            text: t['text'] as String,
            left: box.map((p) => p[0].toDouble()).reduce(math.min),
            top: box.map((p) => p[1].toDouble()).reduce(math.min),
            bottom: box.map((p) => p[1].toDouble()).reduce(math.max),
          );
        }(),
];

/// [sections]: measures whose staves a section mark hands to other parts than their system's.
/// [voiceTies]: also pair bar-opening tie stops with another voice's start ([_proposeVoiceTies]).
void _applyParts(
  List<SystemRecord> systems,
  List<Descriptor> parts,
  Map<MeasureRecord, List<int>> sections, {
  required bool voiceTies,
}) {
  final previousGroups = <int, List<NoteOut>>{};
  final history = <int, List<_PlacedGroup>>{};
  var measureBase = 0;
  final pianoFlags = [for (final p in parts) p.piano];
  for (final system in systems) {
    for (final measure in system.measures) {
      final mapping = sections[measure] ?? system.mapping;
      final attrs = <int, (String, int, int, int)>{};
      final shifts = <int, int>{};
      for (var local = 0; local < mapping.length; local++) {
        final global = mapping[local];
        final (sign, line, octave, fifths) = measure.attributes[local]!;
        final tenorBass = _roleTB.contains(parts[global].role);
        final plainTreble = system.descriptors[local].plainTreble && sign == 'G' && line == 2 && octave == 0;
        final shift = tenorBass && plainTreble ? -12 : 0;
        attrs[global] = (sign, line, shift != 0 ? -1 : octave, fifths);
        shifts[local] = shift;
      }
      for (final note in measure.notes) {
        note.pitch += shifts[note.staff]!;
        note.staff = mapping[note.staff];
      }
      measure.groups.forEach((local, groups) {
        final staff = mapping[local];
        for (final group in groups) {
          final previous = previousGroups[staff] ?? const <NoteOut>[];
          proposeGroupTies(previous, group);
          if (voiceTies && group.isNotEmpty) {
            final earlier = history.putIfAbsent(staff, () => []);
            earlier.removeWhere((x) => x.base < measureBase - 4 * measure.length);
            _proposeVoiceTies(earlier, measureBase, system, group);
            earlier.add((base: measureBase, system: system, notes: group));
          }
          previousGroups[staff] = group;
        }
      });
      measureBase += measure.length;
      measure
        ..staves = mapping
        ..attributes = attrs
        ..piano = pianoFlags;
    }
  }
}

typedef _PlacedGroup = ({int base, SystemRecord system, List<NoteOut> notes});

/// A tie into the next bar on a staff holding two voices: homr puts the stop on the bar's first group,
/// but the start on the other voice's note, so the group just before the barline has none. The stop
/// pairs with the nearest earlier group ([earlier], each with its measure's offset) whose started
/// note ends at the barline [measureBase]; its notes there in the stop's voice are tied. Stops inside
/// a bar are left alone.
void _proposeVoiceTies(List<_PlacedGroup> earlier, int measureBase, SystemRecord system, List<NoteOut> group) {
  final stops = [
    for (final n in group)
      if (n.slur.contains('slurStop')) n,
  ];
  if (stops.isEmpty || group.first.start != 0 || earlier.isEmpty) return;
  if (earlier.last.notes.any((n) => n.slur.contains('slurStart'))) return;
  // The stop's voice: the group's notes as long as a stopped note. homr marks the stop on the tied
  // voice's top note; chord notes above it are not tied.
  final lengths = {for (final n in stops) n.duration};
  final top = stops.map((n) => n.pitch).reduce(math.max);
  final pitches = {
    for (final n in group)
      if (lengths.contains(n.duration) && n.pitch <= top) n.pitch,
  };
  for (final candidate in earlier.reversed.skip(1)) {
    if (!candidate.notes.any((n) => n.slur.contains('slurStart'))) continue;
    final ends = [
      for (final n in candidate.notes)
        if (candidate.base + n.start + n.duration == measureBase && pitches.contains(n.pitch)) n,
    ];
    if (ends.isEmpty) continue;
    // A slur from another voice that runs over a system break is drawn in two halves, and the second half
    // may stop on any note: without the start on the tied note itself, the stop's pitch proves no tie
    // (s26 m117: the lower voice's slur, and an untied whole note above it).
    if (candidate.system != system && !ends.any((n) => n.slur.contains('slurStart'))) return;
    for (final n in ends) {
      n.tie = true;
    }
    return;
  }
}

/// Distinct Hangul syllables read in the band under staff [k] of [system], down to the next staff (or
/// seven units under the last). Distinct: stems and noteheads read as a row of one syllable (이이이이이)
/// are not a line of words.
int _wordsUnder(Map<String, dynamic> page, List<BackStaff> system, int k, double sx, double sy) {
  final texts = (page['lyricTexts'] as List?)?.cast<Map>() ?? const [];
  final staff = system[k];
  final x0 = system.map((s) => s.minX).reduce(math.min) * sx, x1 = system.map((s) => s.maxX).reduce(math.max) * sx;
  final y0 = staff.maxY * sy, y1 = (k + 1 < system.length ? system[k + 1].minY : staff.maxY + 7 * staff.unit) * sy;
  final syllables = <int>{};
  for (final t in texts) {
    final box = (t['box'] as List).cast<List>();
    final cx = box.map((p) => (p[0] as num).toDouble()).reduce((a, b) => a + b) / box.length;
    final cy = box.map((p) => (p[1] as num).toDouble()).reduce((a, b) => a + b) / box.length;
    if (cx < x0 || cx > x1 || cy < y0 || cy > y1) continue;
    syllables.addAll((t['text'] as String).runes.where((r) => r >= 0xAC00 && r <= 0xD7A3));
  }
  return syllables.length;
}

/// Piano flags corrected by the words read under each staff ([words], Hangul syllables). The brace test takes a
/// choir's bracket for a brace now and then:
/// - braced twice (two pairs of piano flags), a system has one piano: a run with sung words under its staves,
///   beside a run with none, is the choir (찬양 그의 영광을: words under the top staff of a bracketed choir pair).
///   A few stray syllables under a piano hand (어요! under the right hand) are no words beside a run with many.
/// - two staves alone are a choir when real lines of words run under them ([choirPair]: a choir pair printed
///   as a system of its own above the piano's, 찬양 그의 영광을 p9).
/// A system of two staves with real lines of words under them (six syllables or more): a choir pair,
/// whatever its brace says or the braces of the song's piano-only systems.
bool choirPair(List<int> words) => words.length == 2 && words[0] + words[1] >= 6;

List<bool> sungPairs(List<bool> piano, List<int> words) {
  final runs = <List<int>>[];
  for (var k = 0; k < piano.length; k++) {
    if (!piano[k]) continue;
    // Four flags in a row are two braces (a piano has two hands).
    if (k > 0 && piano[k - 1] && runs.last.length < 2) {
      runs.last.add(k);
    } else {
      runs.add([k]);
    }
  }
  if (choirPair(words)) return [false, false];
  if (runs.length < 2) return piano;
  int count(List<int> run) => run.fold(0, (n, k) => n + words[k]);
  final most = runs.map(count).reduce(math.max);
  bool worded(List<int> run) => count(run) >= 3 && 4 * count(run) >= most;
  if (!runs.any((r) => !worded(r)) || !runs.any(worded)) return piano;
  return [for (var k = 0; k < piano.length; k++) piano[k] && !runs.any((r) => r.contains(k) && worded(r))];
}

/// Whether sung words were read under the system's staves: any Hangul syllable in the page's
/// lyric-line reading (the whole-page reading also turns notes into stray syllables). Null
/// for pages read before lyric lines were.
bool? _worded(Map<String, dynamic> page, List<BackStaff> system, double sx, double sy) {
  final texts = (page['lyricTexts'] as List?)?.cast<Map>();
  if (texts == null) return null;
  final last = system.last;
  final x0 = system.map((s) => s.minX).reduce(math.min) * sx, x1 = system.map((s) => s.maxX).reduce(math.max) * sx;
  final y0 = system.first.minY * sy, y1 = (last.maxY + 7 * last.unit) * sy;
  var syllables = 0;
  for (final t in texts) {
    final box = (t['box'] as List).cast<List>();
    final cx = box.map((p) => (p[0] as num).toDouble()).reduce((a, b) => a + b) / box.length;
    final cy = box.map((p) => (p[1] as num).toDouble()).reduce((a, b) => a + b) / box.length;
    if (cx < x0 || cx > x1 || cy < y0 || cy > y1) continue;
    syllables += (t['text'] as String).runes.where((r) => r >= 0xAC00 && r <= 0xD7A3).length;
  }
  return syllables > 0;
}

/// A treble part with notes in many measures and never a word, in a song whose sung parts carry
/// words, is an instrument: a duet's Primo or an obbligato over the choir (Joy to the World's Primo
/// was read as an alto). A label naming a voice keeps it sung; bass and octave-treble staves are left
/// alone, since a closed score prints the words once, between its staves.
void wordlessInstruments(List<MeasureRecord> written, List<Descriptor> parts) {
  final played = <int, int>{}, worded = <int, int>{};
  for (final m in written) {
    for (final staff in {for (final n in m.notes) n.staff}) {
      played.update(staff, (v) => v + 1, ifAbsent: () => 1);
    }
    for (final staff in {
      for (final l in [...m.lyrics, ...m.waitingLyrics]) l[0] as int,
    }) {
      worded.update(staff, (v) => v + 1, ifAbsent: () => 1);
    }
  }
  bool sings(int p) => (worded[p] ?? 0) >= 0.3 * (played[p] ?? 0) && (worded[p] ?? 0) >= 4;
  // A few marks read as words (ff as 프프) do not make a part sung: under a tenth of its measures.
  final wordless = [
    for (var p = 0; p < parts.length; p++)
      if (!parts[p].piano &&
          parts[p].role == null &&
          parts[p].plainTreble &&
          (played[p] ?? 0) >= 8 &&
          (worded[p] ?? 0) * 10 <= (played[p] ?? 0) &&
          [for (var o = 0; o < parts.length; o++) o != p && !parts[o].piano && sings(o)].contains(true))
        p,
  ];
  for (final p in wordless) {
    parts[p].piano = true;
  }
  if (wordless.isEmpty) return;
  for (final m in written) {
    m.lyrics.removeWhere((l) => wordless.contains(l[0]));
    m.waitingLyrics.removeWhere((l) => wordless.contains(l[0]));
    m.lyricDoubts.removeWhere((l) => wordless.contains(l[0]));
    for (final (k, staff) in m.staves.indexed) {
      if (wordless.contains(staff) && k < m.piano.length) m.piano[k] = true;
    }
  }
}

/// A tie holds one pitch: the note a tie reaches over the barline sounds what it was tied from, so
/// an accidental printed only before the barline still holds (s07: Db5 tied into the next measure,
/// written there without its flat). Only a note of the same written letter a semitone off changes.
void tiedPitchesAcrossBarlines(List<MeasureRecord> written) {
  for (var i = 0; i + 1 < written.length; i++) {
    final m = written[i], next = written[i + 1];
    for (final n in m.notes) {
      if (!n.tie || n.start + n.duration < m.length || n.writtenStep == null) continue;
      for (final o in next.notes) {
        if (o.staff == n.staff && o.start == 0 && o.writtenStep == n.writtenStep && (o.pitch - n.pitch).abs() == 1) {
          o.pitch = n.pitch;
        }
      }
    }
  }
}

/// The rows between [staff] and its neighbours on the page, whose heads are its own.
(double, double) _reach(List<ScanStaff> staffs, ScanStaff staff) {
  final most = 7 * staff.averageUnitSize;
  var above = staff.minY - most, below = staff.maxY + most;
  for (final other in staffs) {
    if (identical(other, staff) || other.maxX < staff.minX || other.minX > staff.maxX) continue;
    if (other.maxY < staff.minY) above = math.max(above, (other.maxY + staff.minY) / 2);
    if (other.minY > staff.maxY) below = math.min(below, (other.minY + staff.maxY) / 2);
  }
  return (above, below);
}
