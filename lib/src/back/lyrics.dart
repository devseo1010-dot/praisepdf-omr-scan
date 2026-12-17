/// Lyrics for a scan: Hangul lines that page OCR read under a sung staff, linked to that staff's
/// note onsets. The reader gives no note x positions, so each onset's x is estimated inside its
/// measure box and the syllables are aligned to the onsets in order.
library;

import 'dart:math' as math;

import 'package:omr_core/song_layout.dart' show alignMonotone;

import '../types.dart' show ScanStaff;
import 'align_onsets.dart' show npMedianOf;
import 'common_hangul.dart';
import 'notation.dart' show NoteOut;
import 'one_stem.dart' show clefStep;
import 'parts.dart';

bool _hangul(int code) => code >= 0xAC00 && code <= 0xD7A3;

/// One Hangul syllable on a page, in page points.
class PageSyllable {
  String text;

  /// Each text read for this ink, weighted by the readings' confidence.
  final votes = <String, double>{};
  final double x, y;

  /// The height of the text it was read in: about one syllable's width.
  final double size;

  /// Which OCR text it came from: syllables of one text never stand for each other.
  final int reading;

  /// Its left and right edge; a syllable without its own span gets [size] around [x].
  final double left, right;

  /// OCR's confidence in the text it came from (Vision gives 0.3, 0.5 or 1).
  final double score;

  /// Whether another reading of the same ink read something else.
  bool disputed = false;

  /// An I read alone as a bar (|, 1, l, ㅣ): the word I among English words, a barline elsewhere.
  /// Other readings of its ink that outvote the I make it that syllable (고 read 1 once, 고 three times).
  bool bar;

  /// What else OCR read for this ink: its next readings, and other readings' texts here.
  final others = <String>{};

  /// The color it is printed in ('k' black, 'r' red, 'b' blue...: inkColor), when known. Words in
  /// another color than their neighbours are another version of the lyrics, typed over the score.
  String? ink;

  /// Whether [ink] was taken from the readings around it, the reading having no ink of its own.
  bool inkGuessed = false;
  PageSyllable(
    this.text,
    this.x,
    this.y, [
    this.size = 0,
    this.reading = 0,
    double? left,
    double? right,
    this.score = 1,
    this.bar = false,
  ]) : left = left ?? x - size / 2,
       right = right ?? x + size / 2;
}

/// The ink most of [line]'s syllables are printed in, when known.
String? _inkOf(List<PageSyllable> line) {
  final counts = <String, int>{};
  for (final s in line) {
    if (s.ink case final ink?) counts.update(ink, (n) => n + 1, ifAbsent: () => 1);
  }
  return counts.isEmpty ? null : counts.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
}

/// Whether two syllables look alike: Hangul sharing its first consonant, vowel or final
/// consonant; English pieces of one length differing in one letter (say for sav).
bool _sharesJamo(String a, String b) {
  if (!_hangul(a.runes.first) || !_hangul(b.runes.first)) {
    if (a.length != b.length) return false;
    var differ = 0;
    for (var i = 0; i < a.length; i++) {
      if (a[i].toLowerCase() != b[i].toLowerCase()) differ++;
    }
    return differ == 1;
  }
  final x = a.runes.first - 0xAC00, y = b.runes.first - 0xAC00;
  if (x < 0 || y < 0 || x > 11171 || y > 11171) return false;
  return x ~/ 588 == y ~/ 588 || (x % 588) ~/ 28 == (y % 588) ~/ 28 || (x % 28 != 0 && x % 28 == y % 28);
}

/// Index pairs of a longest common subsequence of [a] and [b].
List<(int, int)> _lcsPairs(List<String> a, List<String> b) {
  final n = a.length, k = b.length;
  final dp = List.generate(n + 1, (_) => List.filled(k + 1, 0));
  for (var i = n - 1; i >= 0; i--) {
    for (var j = k - 1; j >= 0; j--) {
      dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : math.max(dp[i + 1][j], dp[i][j + 1]);
    }
  }
  final out = <(int, int)>[];
  var i = 0, j = 0;
  while (i < n && j < k) {
    if (a[i] == b[j]) {
      out.add((i++, j++));
    } else if (dp[i + 1][j] >= dp[i][j + 1]) {
      i++;
    } else {
      j++;
    }
  }
  return out;
}

/// OCR's confidence in [t]. A syllable read again alone where ink had no reading was looked for on
/// purpose: OCR's lowest confidence there still counts as one plain reading.
double _score(Map t) {
  final score = (t['score'] as num?)?.toDouble() ?? 1;
  return t['retry'] == true ? math.max(score, 0.5) : score;
}

bool _latin(int code) => (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A);

/// Words printed near staves that are not sung: dynamics, tempo and expression marks, sections.
const _notSung = {
  'p',
  'pp',
  'ppp',
  'mp',
  'mf',
  'f',
  'ff',
  'fff',
  'sf',
  'sfz',
  'fp',
  'cresc',
  'decresc',
  'dim',
  'rit',
  'ritard',
  'rall',
  'accel',
  'tempo',
  'fine',
  'coda',
  'segno',
  'ds',
  'dc',
  'legato',
  'marcato',
  'rubato',
  'poco',
  'molto',
  'piu',
  'meno',
  'subito',
  'unis',
  'unison',
  'div',
  'divisi',
  'solo',
  'tutti',
  'soli',
  'refrain',
  'chorus',
  'verse',
  'soprano',
  'alto',
  'tenor',
  'bass',
  'piano',
  'organ',
  'women',
  'men',
  'ad',
  'lib',
  'simile',
  'sim',
  'opt',
  'breath',
  'hum',
  'mm',
  'fermata',
  'maestoso',
  'andante',
  'allegro',
  'moderato',
  'adagio',
  'largo',
  'lento',
  'dolce',
  'espress',
  'evenly',
  'divide',
  'ethereal',
  'majestically',
  'broadly',
  'broader',
  'slower',
  'faster',
  'forcefully',
  'expressively',
  'warmth',
  'loco',
  'cued',
  'sop',
  'cantabile',
  'senza',
  'con',
  'ped',
  'rh',
  'lh',
};

/// Sung sounds and cries that can stand alone.
const _calls = {
  'oh',
  'o',
  'ah',
  'uh',
  'uhm',
  'um',
  'oo',
  'ooh',
  'hm',
  'hmm',
  'woo',
  'la',
  'amen',
  'hallelujah',
  'alleluia',
};

/// A one-letter word that is sung (I need Thee, a, O).
const _sungLetters = {'I', 'a', 'A', 'O', 'o'};

/// The sung units of [runes] as (first, last) rune indexes: each Hangul syllable, and each piece of
/// an English word between spaces and hyphens ("af - ford", "ev'ry"), apostrophes kept. Pieces of a
/// token with a digit, slash or bracket (F2, A7/G, (no breath)) and marks like mf or rit. are not
/// sung.
List<(int, int)> lyricUnits(List<int> runes) {
  // OCR reads a lone sung "I" as 1, | or l; beside English words it is the word I.
  if (RegExp(r'[A-Za-z]{2}').hasMatch(String.fromCharCodes(runes))) {
    for (var i = 0; i < runes.length; i++) {
      final alone =
          (i == 0 || runes[i - 1] == 0x20) && (i + 1 == runes.length || const {0x20, 0x2C}.contains(runes[i + 1]));
      if (alone && const {0x31, 0x7C, 0x6C}.contains(runes[i])) runes[i] = 0x49;
    }
  }
  final whole = String.fromCharCodes(runes);
  // A text with a direction in it (2nd time to Coda, a tempo) is a direction, every word of it; a
  // text with no small letter is chord symbols (Am7 D/F# read AMT DIFE), all but a sung I or O.
  final direction = whole
      .toLowerCase()
      .split(RegExp(r'[\s\-]+'))
      .any(
        (t) =>
            RegExp(r'^[0-9]+[a-z]+$').hasMatch(t) ||
            (t.length >= 3 && _notSung.contains(t.replaceAll(RegExp('[^a-z]'), ''))),
      );
  final small = RegExp('[a-z]').hasMatch(whole);
  // Chord symbols alone (Am, Em Dsus).
  final chords = RegExp(r'^[A-G](m|maj|sus|dim|aug|add)+$|^sus$');
  if (whole.trim().split(RegExp(r'\s+')).every(chords.hasMatch)) return const [];
  final out = <(int, int)>[];
  var i = 0;
  while (i < runes.length) {
    if (runes[i] == 0x20) {
      i++;
      continue;
    }
    var j = i;
    while (j < runes.length && runes[j] != 0x20) {
      j++;
    }
    // One token: runes[i, j).
    final token = String.fromCharCodes(runes.sublist(i, j));
    final letters = token.replaceAll(RegExp(r'[^A-Za-z]'), '');
    final plain =
        !direction &&
        !RegExp(r'[0-9/()\[\]{}#♯♭]').hasMatch(token) &&
        !_notSung.contains(letters.toLowerCase()) &&
        // mf read as myf, pp as ppy.
        !RegExp(r'^[mpfszy]*[fp][mpfszy]*$').hasMatch(letters.toLowerCase()) &&
        (small ? letters.length < 2 || letters != letters.toUpperCase() : const {'I', 'O'}.contains(letters));
    for (var k = i; k < j; k++) {
      if (_hangul(runes[k])) {
        out.add((k, k));
      } else if (_latin(runes[k]) && plain) {
        var e = k;
        while (e + 1 < j && (_latin(runes[e + 1]) || runes[e + 1] == 0x27 || runes[e + 1] == 0x2019)) {
          e++;
        }
        // An apostrophe opening the piece belongs to it ('ry).
        final b = k > i && (runes[k - 1] == 0x27 || runes[k - 1] == 0x2019) ? k - 1 : k;
        final word = String.fromCharCodes(runes.sublist(b, e + 1));
        // A piece with no vowel (mt, 2nd read znd) is a misread mark.
        final voiced = RegExp('[aeiouyAEIOUY]').hasMatch(word);
        if ((e > k && voiced) || _sungLetters.contains(word)) out.add((b, e));
        k = e;
      }
    }
    i = j;
  }
  return out;
}

/// An English piece without the capitals OCR puts inside it where a small letter looks like its capital (aS, WOn, tO).
String _cased(String word) {
  if (!RegExp(r'^[A-Za-z]+$').hasMatch(word) || word == word.toUpperCase()) return word;
  final rest = word.substring(1).toLowerCase();
  return (RegExp('^[a-z]').hasMatch(word) ? word[0] : word[0].toUpperCase()) + rest;
}

/// The English words the page prints with hyphens between their syllables (Chris-tian), joined, and the syllables'
/// first and last letters: where another reading of the word lost its hyphen it is sung on as many notes.
Map<String, List<(int, int)>> _dividedWords(List<Map> texts) {
  final out = <String, List<(int, int)>>{};
  for (final t in texts) {
    for (final m in RegExp("[A-Za-z']+(?: ?- ?[A-Za-z']+)+").allMatches(t['text'] as String? ?? '')) {
      final pieces = m[0]!.toLowerCase().split(RegExp(' ?- ?'));
      var at = 0;
      out[pieces.join()] ??= [for (final p in pieces) (at, (at += p.length) - 1)];
    }
  }
  return out;
}

/// Whether OCR read a text upside down ([points]: its box from the text's own top left corner on): marks and pieces of
/// neighbouring syllables, never a line of words.
bool _upsideDown(List<(double, double)> points) {
  if (points.length < 4) return false;
  final dx = points[1].$1 - points[0].$1, dy = points[1].$2 - points[0].$2;
  return dx < 0 && dx.abs() >= dy.abs();
}

/// The sung units of a page's OCR texts (see [lyricUnits]). A text's own character spans are used
/// when OCR gave them; otherwise its characters are spread evenly across its box. Spaces and dashes
/// carry no usable span, so only the units' spans are checked.
List<PageSyllable> pageSyllables(List<Map> texts) {
  final out = <PageSyllable>[];
  // A color only separates lines when the page prints words in it (Korean typed in red over the
  // English); a red pencil mark touching one black syllable must not pull that syllable out.
  final inks = <String, int>{};
  for (final t in texts) {
    if (t['ink'] case final String ink) inks.update(ink, (n) => n + 1, ifAbsent: () => 1);
  }
  final total = inks.values.fold(0, (a, b) => a + b);
  final colors = {
    for (final MapEntry(:key, :value) in inks.entries)
      if (key != 'k' && value >= 0.15 * total) key,
  };
  final divided = _dividedWords(texts);
  for (final (reading, t) in texts.indexed) {
    final text = t['text'] as String? ?? '';
    final points = [
      for (final p in (t['box'] as List? ?? const []).cast<List>())
        ((p[0] as num).toDouble(), (p[1] as num).toDouble()),
    ];
    if (text.isEmpty || points.isEmpty || _upsideDown(points)) continue;
    final bar = const {'|', '1', 'l', 'ㅣ'}.contains(text.trim());
    final runes = bar ? 'I'.runes.toList() : text.runes.toList();
    final units = [
      for (final (a, b) in lyricUnits(runes))
        if (divided[String.fromCharCodes(runes.sublist(a, b + 1)).toLowerCase()] case final pieces?)
          for (final (from, to) in pieces) (a + from, a + to)
        else
          (a, b),
    ];
    if (units.isEmpty) continue;
    final x0 = points.map((p) => p.$1).reduce(math.min), x1 = points.map((p) => p.$1).reduce(math.max);
    final y0 = points.map((p) => p.$2).reduce(math.min), y1 = points.map((p) => p.$2).reduce(math.max);
    // Syllables are about as tall as wide: several in a box far taller than their share of its width
    // are two lines' syllables read as one, one over the other (람 over 은 read as 람은).
    if (units.length >= 2 && y1 - y0 > 1.6 * (x1 - x0) / units.length) continue;
    final y = (y0 + y1) / 2;
    // OCR gives a character's edges right to left now and then (어 spanned 904..865).
    final spans = [
      for (final c in (t['chars'] as List? ?? const []).cast<List>())
        (
          math.min((c[0] as num).toDouble(), (c[1] as num).toDouble()),
          math.max((c[0] as num).toDouble(), (c[1] as num).toDouble()),
        ),
    ];
    // Spans as wide as the whole text mean OCR only knew the text's box.
    // Word-level spans repeat one box for several characters: then the centers do not advance.
    final unitSpans = [
      if (spans.length == runes.length)
        for (final (a, b) in units) (spans[a].$1, spans[b].$2),
    ];
    var advancing = true;
    for (var i = 1; i < unitSpans.length; i++) {
      final a = unitSpans[i - 1], b = unitSpans[i];
      if ((b.$1 + b.$2) / 2 <= (a.$1 + a.$2) / 2) advancing = false;
    }
    final own =
        unitSpans.isNotEmpty &&
        advancing &&
        unitSpans.every((s) => s.$1 >= x0 - 1 && s.$2 <= x1 + 1) &&
        (unitSpans.length == 1 || unitSpans.every((s) => s.$2 - s.$1 < 0.9 * (x1 - x0)));
    // OCR's next readings of the whole text, unit by unit where they split alike.
    final alternatives = [
      for (final alt in (t['alts'] as List? ?? const []).cast<String>().skip(1))
        if (lyricUnits(alt.runes.toList()) case final au when au.length == units.length)
          [for (final (a, b) in au) String.fromCharCodes(alt.runes.toList().sublist(a, b + 1))],
    ];
    for (final (u, (a, b)) in units.indexed) {
      final (l, r) = own ? unitSpans[u] : (x0 + (x1 - x0) * a / runes.length, x0 + (x1 - x0) * (b + 1) / runes.length);
      out.add(
        PageSyllable(
            _cased(String.fromCharCodes(runes.sublist(a, b + 1))),
            (l + r) / 2,
            y,
            y1 - y0,
            reading,
            l,
            r,
            _score(t),
            bar,
          )
          ..others.addAll([for (final alt in alternatives) alt[u]])
          ..ink = colors.isEmpty || t['ink'] == null ? null : (colors.contains(t['ink']) ? t['ink'] as String : 'k'),
      );
    }
  }
  return out;
}

/// Settles the inks of a song's page syllables ([pages], each page's in a list). Where the song
/// prints its English in one ink and a second ink carries Hangul lines with hardly any English, the
/// English pieces in that second ink are the printed words under the typed ones, read where the two
/// overlap (their, ders in red over the black English): they go. Then a reading with no ink of its
/// own (read from a band strip, or its box takes in red and black alike) is in the ink of the other
/// readings of its script at its place (온 read over the red 온), else black.
void _settleInks(Iterable<List<PageSyllable>> pages) {
  bool latin(PageSyllable s) => !_hangul(s.text.runes.first);
  final hangul = <String, int>{}, english = <String, int>{};
  for (final page in pages) {
    for (final s in page) {
      if (s.ink case final ink?) (latin(s) ? english : hangul).update(ink, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  final stray = {
    for (final MapEntry(key: ink, value: n) in english.entries)
      if ((hangul[ink] ?? 0) >= 3 * n && english.entries.any((e) => e.key != ink && e.value >= math.max(8, 3 * n))) ink,
  };
  for (final page in pages) {
    page.removeWhere((s) => latin(s) && stray.contains(s.ink));
    final inked = [
      for (final s in page)
        if (s.ink != null) s,
    ];
    if (inked.isEmpty) continue;
    for (final s in page) {
      if (s.ink != null) continue;
      final counts = <String, int>{};
      for (final o in inked) {
        if (o.reading == s.reading || latin(o) != latin(s)) continue;
        if ((o.y - s.y).abs() >= 0.5 * math.max(o.size, s.size)) continue;
        if (math.min(o.right, s.right) - math.max(o.left, s.left) <=
            0.5 * math.min(o.right - o.left, s.right - s.left)) {
          continue;
        }
        counts.update(o.ink!, (n) => n + 1, ifAbsent: () => 1);
      }
      // With none there it is black, the page's own print.
      s
        ..ink = counts.isEmpty ? 'k' : counts.entries.reduce((a, b) => a.value >= b.value ? a : b).key
        ..inkGuessed = counts.isNotEmpty;
    }
  }
}

final _vowel = RegExp('[aeiouyAEIOUY]');

/// An English word OCR read whole that spans several notes ("El-sha-ddai-" printed with tight
/// hyphens reads Elshaddai): one piece per note under it, cut where the notes' midpoints fall,
/// moved to the nearest cut that leaves a vowel on both sides. A Hangul syllable, or a word under
/// one note, stays whole.
List<PageSyllable> _splitOverNotes(PageSyllable s, List<double> noteXs) {
  final text = s.text;
  if (!RegExp(r'^[A-Za-z]').hasMatch(text) || text.length < 4) return [s];
  final width = s.right - s.left;
  final inside = [
    for (final x in noteXs.toSet().toList()..sort())
      if (x > s.left + 0.05 * width && x < s.right - 0.05 * width) x,
  ];
  if (inside.length < 2) return [s];
  final cuts = <int>[];
  for (var i = 0; i + 1 < inside.length; i++) {
    final mid = (inside[i] + inside[i + 1]) / 2;
    final at = (mid - s.left) / width * text.length;
    int? best;
    for (var c = (cuts.lastOrNull ?? 0) + 1; c < text.length; c++) {
      if (!_vowel.hasMatch(text.substring(cuts.lastOrNull ?? 0, c)) || !_vowel.hasMatch(text.substring(c))) continue;
      if (best == null || (c - at).abs() < (best - at).abs()) best = c;
    }
    if (best == null) break;
    cuts.add(best);
  }
  if (cuts.isEmpty) return [s];
  final bounds = [0, ...cuts, text.length];
  return [
    for (var i = 0; i + 1 < bounds.length; i++)
      PageSyllable(
          text.substring(bounds[i], bounds[i + 1]),
          s.left + width * (bounds[i] + bounds[i + 1]) / 2 / text.length,
          s.y,
          s.size,
          s.reading,
          s.left + width * bounds[i] / text.length,
          s.left + width * bounds[i + 1] / text.length,
          s.score,
        )
        ..votes.addAll(s.votes)
        ..ink = s.ink,
  ];
}

/// Onsets in [m] of [staff] where every note only continues a tie: no syllable is sung there.
Set<int> _held(MeasureRecord m, MeasureRecord? previous, int staff) {
  bool tiedIn(NoteOut n) =>
      m.notes.any((o) => o.staff == staff && o.tie && o.pitch == n.pitch && o.start + o.duration == n.start) ||
      (n.start == 0 &&
          previous != null &&
          previous.notes.any(
            (o) => o.staff == staff && o.tie && o.pitch == n.pitch && o.start + o.duration >= previous.length,
          ));
  final byStart = <int, List<NoteOut>>{};
  for (final n in m.notes) {
    if (n.staff == staff) byStart.putIfAbsent(n.start, () => []).add(n);
  }
  return {
    for (final e in byStart.entries)
      if (e.value.every(tiedIn)) e.key,
  };
}

/// Estimated x of each onset in [m]. The reader gives no note positions, so the measure is laid
/// out the way engravers space notes: every onset of any staff takes room growing with the time
/// to the next one, less than in proportion. A system's first measure starts after its clef and
/// key signature.
double Function(int tick) _onsetX(MeasureRecord m, double sp, {required bool first}) {
  final grid = {for (final n in m.notes) n.start, m.length}.toList()..sort();
  final room = <int, double>{};
  var total = 0.0;
  for (var i = 0; i + 1 < grid.length; i++) {
    room[grid[i]] = total;
    total += math.pow(math.max(1, grid[i + 1] - grid[i]), 0.6).toDouble();
  }
  var x0 = m.box[0];
  final w = m.box[2] - m.box[0];
  if (first) {
    final fifths = m.attributes.values.map((a) => a.$4.abs()).fold(0, math.max);
    x0 += math.min(0.5 * w, sp * (4.5 + 1.1 * fifths));
  }
  final span = m.box[2] - x0;
  return (tick) => x0 + span * (0.04 + 0.9 * (total > 0 ? (room[tick] ?? 0) / total : 0));
}

/// Centre x of each notehead column of [staff] between image x [x0] and [x1], left to right,
/// scaled by [sx] to page display units. Heads closer than a staff space apart (a chord's second)
/// are one column.
List<double> headColumns(ScanStaff staff, double x0, double x1, double sx) {
  final heads = [
    for (final h in staff.noteHeads)
      if (h.$1 >= x0 && h.$1 < x1) h.$1,
  ]..sort();
  final unit = staff.averageUnitSize;
  final columns = <List<double>>[];
  for (final x in heads) {
    if (columns.isEmpty || x - columns.last.first > 1.1 * unit) {
      columns.add([x]);
    } else {
      columns.last.add(x);
    }
  }
  return [for (final c in columns) sx * c.reduce((a, b) => a + b) / c.length];
}

/// x of each sounding onset of [staff] (local [local]) in [m]: the notehead column the reader saw
/// there where the onsets and columns line up, else the engraver-style estimate.
Map<int, double> _onsetColumns(MeasureRecord m, int staff, int local, double sp, {required bool first}) {
  final ticks = {
    for (final n in m.notes)
      if (n.staff == staff) n.start,
  }.toList()..sort();
  final estimate = _onsetX(m, sp, first: first);
  final out = {for (final t in ticks) t: estimate(t)};
  final heads = m.headColumns[local] ?? const <double>[];
  if (heads.isEmpty || ticks.isEmpty) return out;
  if (heads.length == ticks.length) {
    for (var i = 0; i < ticks.length; i++) {
      out[ticks[i]] = heads[i];
    }
    return out;
  }
  final seen = <int, double>{
    for (final (i, c) in alignMonotone(
      ticks.length,
      heads.length,
      (i, c) => (out[ticks[i]]! - heads[c]).abs(),
      skipA: 4 * sp,
    ))
      i: heads[c],
  };
  // An onset no column took keeps its estimate, kept between the columns its neighbours took.
  var low = double.negativeInfinity;
  for (var i = 0; i < ticks.length; i++) {
    final high =
        [
          for (var j = i + 1; j < ticks.length; j++)
            if (seen.containsKey(j)) seen[j]!,
        ].firstOrNull ??
        double.infinity;
    out[ticks[i]] = seen[i] ?? out[ticks[i]]!.clamp(low, high);
    low = out[ticks[i]]!;
  }
  return out;
}

/// [syllables] without the texts read from the noteheads of [system] (으으으으으 in the tenor notes over the bass staff):
/// most of such a text's letters stand on printed heads, where no word can be.
List<PageSyllable> _offHeads(List<PageSyllable> syllables, List<MeasureRecord> system) {
  final heads = <(double, double, double)>[];
  for (final (i, m) in system.indexed) {
    for (final (local, span) in (m.staffSpans ?? const <List<double>>[]).indexed) {
      if (local >= m.staves.length) break;
      final staff = m.staves[local], sp = (span[1] - span[0]) / 4;
      final (sign, line, _, _) = m.attributes[staff] ?? ('', 0, 0, 0);
      final reference = clefStep[sign];
      if (sp <= 0 || reference == null) continue;
      final xs = _onsetColumns(m, staff, local, sp, first: i == 0);
      for (final n in m.notes) {
        final step = n.writtenStep, x = xs[n.start];
        if (n.staff != staff || step == null || x == null) continue;
        heads.add((x, span[1] - (line - 1) * sp - (step - reference) * sp / 2, sp));
      }
    }
  }
  final total = <int, int>{}, on = <int, int>{};
  for (final s in syllables) {
    total.update(s.reading, (n) => n + 1, ifAbsent: () => 1);
    if (heads.any((h) {
      final (x, y, sp) = h;
      return x > s.left - 0.3 * sp && x < s.right + 0.3 * sp && (y - s.y).abs() < 0.5 * s.size + 0.2 * sp;
    })) {
      on.update(s.reading, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  return [
    for (final s in syllables)
      if (total[s.reading]! < 2 || (on[s.reading] ?? 0) < 0.6 * total[s.reading]!) s,
  ];
}

/// Parts that sing one rhythm in a measure sing one text: where two lines of a verse have the same
/// onsets and differ in a few look-alike Hangul syllables, the syllable the song sings more often
/// (more than twice as often, and three times at least) is the reading (할럴투야 under the tenor
/// beside the soprano's 할렐루야).
void _partsAgree(List<MeasureRecord> written) {
  final inSong = <String, int>{};
  for (final m in written) {
    for (final l in m.lyrics) {
      inSong.update(l[3] as String, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  final changes = <(List, String)>[];
  for (final m in written) {
    final lines = <(int, int), List<List>>{};
    for (final l in m.lyrics) {
      (lines[(l[0] as int, l[2] as int)] ??= []).add(l);
    }
    for (final line in lines.values) {
      line.sort((a, b) => (a[1] as int).compareTo(b[1] as int));
    }
    for (final a in lines.entries) {
      for (final b in lines.entries) {
        if (a.key.$1 == b.key.$1 || a.key.$2 != b.key.$2) continue;
        final x = a.value, y = b.value;
        if (x.length < 2 || x.length != y.length) continue;
        if ([for (var i = 0; i < x.length; i++) x[i][1] == y[i][1]].contains(false)) continue;
        final differ = [
          for (var i = 0; i < x.length; i++)
            if (x[i][3] != y[i][3]) i,
        ];
        if (differ.isEmpty || differ.length * 3 > x.length) continue;
        for (final i in differ) {
          final mine = x[i][3] as String, theirs = y[i][3] as String;
          if (!_hangul(mine.runes.first) || !_hangul(theirs.runes.first) || !_sharesJamo(mine, theirs)) continue;
          final n = inSong[mine] ?? 0, other = inSong[theirs] ?? 0;
          if (other >= 3 && other > 2 * n) changes.add((x[i], theirs));
        }
      }
    }
  }
  for (final (l, text) in changes) {
    l[3] = text;
  }
}

/// Choir words repeat (할렐루야, 영원히): a syllable whose two neighbours appear around another
/// syllable at least three times in the song, and around this one only here, is that other one
/// misread (할렐투야 -> 할렐루야). Runs over each staff and verse in reading order.
void _repeatedWords(List<MeasureRecord> written, Map<List, Map<String, double>> candidates) {
  final runs = <(int, int), List<List>>{};
  // Only a doubtful syllable is changed: a plain clear reading (하세 among many 하세요) stays.
  final doubted = <List>{};
  for (final m in written) {
    for (final l in m.lyrics) {
      if (m.lyricDoubts.any((d) => d[0] == l[0] && d[1] == l[1] && d[2] == l[2])) doubted.add(l);
    }
    final sorted = [...m.lyrics]..sort((a, b) => (a[1] as int).compareTo(b[1] as int));
    for (final l in sorted) {
      (runs[(l[0] as int, l[2] as int)] ??= []).add(l);
    }
  }
  // A syllable read nowhere else in the song (투 among many 할렐루야) is as doubtful as one OCR doubted.
  final inSong = <String, int>{};
  for (final run in runs.values) {
    for (final l in run) {
      inSong.update(l[3] as String, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  final counts = <String, Map<String, int>>{};
  for (final run in runs.values) {
    for (var i = 1; i + 1 < run.length; i++) {
      final key = '${run[i - 1][3]}|${run[i + 1][3]}';
      (counts[key] ??= {}).update(run[i][3] as String, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  // Decide on the words as read, then change them, so one change does not move another's context.
  final changes = <(List, String)>[];
  for (final run in runs.values) {
    for (var i = 1; i + 1 < run.length; i++) {
      final around = counts['${run[i - 1][3]}|${run[i + 1][3]}']!;
      final best = around.entries.reduce((a, b) => b.value > a.value ? b : a);
      // A clear reading met once yields only to a look-alike (렌 for 렐, 추 for 주), not to another
      // word that fits the phrase elsewhere (사 그 크신 beside 사랑 크신).
      // A doubtful syllable read more than once yields only to a look-alike too (또 read three
      // times, between 람 and 한 where the song sings 귀 three times).
      final text = run[i][3] as String;
      if ((doubted.contains(run[i])
              ? best.value >= 3 && ((candidates[run[i]]?[text] ?? 0) <= 0.5 || _sharesJamo(text, best.key))
              : inSong[run[i][3]] == 1 && best.value >= 4 && _sharesJamo(run[i][3] as String, best.key)) &&
          best.key != run[i][3] &&
          _hangul((run[i][3] as String).runes.first) == _hangul(best.key.runes.first) &&
          around[run[i][3]] == 1)
        changes.add((run[i], best.key));
    }
  }
  // Where the readings' votes (nearly) tie, the syllable the song sings more often wins (극 and 는
  // read once each where the song has 는 twenty times); OCR's next reading wins outright over a
  // syllable read once in the song when few readings have it or it looks alike (는 under a lone 극, 첫
  // for 천; a line read as printed and without its marks gives two alike readings: 구는 for 나는). A clear
  // vote is never overruled (또 read three times stays 또 where the song has 귀 often).
  for (final run in runs.values) {
    for (final l in run) {
      final text = l[3] as String;
      final votes = candidates[l] ?? const <String, double>{};
      if (!_hangul(text.runes.first)) continue;
      final other = votes.keys
          .where(
            (c) =>
                c != text &&
                c.isNotEmpty &&
                _hangul(c.runes.first) &&
                (inSong[c] ?? 0) > (inSong[text] ?? 0) &&
                ((votes[c]! > 0 && votes[c]! > (votes[text] ?? 0) - 0.2) ||
                    (inSong[text] == 1 && ((votes[text] ?? 0) <= 1 || _sharesJamo(text, c)) && (inSong[c] ?? 0) >= 3)),
          )
          .fold<String?>(null, (b, c) => b == null || inSong[c]! > inSong[b]! ? c : b);
      if (other != null && !changes.any((c) => identical(c.$1, l))) changes.add((l, other));
    }
  }
  // A doubtful syllable that makes no word the song sings yields to one of its own readings that
  // does, read at least as often: a two-syllable pair with a neighbour sung elsewhere in the song
  // (기조 -> 가족 where the song sings 족이, 흐로 -> 으로). A syllable Korean is never written in
  // (꾳) yields to a common one read more often (꽃).
  final pairs = <String, int>{};
  for (final run in runs.values) {
    for (var i = 1; i < run.length; i++) {
      pairs.update('${run[i - 1][3]}|${run[i][3]}', (n) => n + 1, ifAbsent: () => 1);
    }
  }
  for (final run in runs.values) {
    for (var i = 0; i < run.length; i++) {
      final l = run[i];
      final text = l[3] as String;
      if (!doubted.contains(l) || !_hangul(text.runes.first) || changes.any((c) => identical(c.$1, l))) continue;
      final votes = candidates[l] ?? const <String, double>{};
      final before = i > 0 ? run[i - 1][3] as String : null,
          after = i + 1 < run.length ? run[i + 1][3] as String : null;
      int support(String y, {required bool own}) =>
          (before == null ? 0 : (pairs['$before|$y'] ?? 0) - (own ? 1 : 0)) +
          (after == null ? 0 : (pairs['$y|$after'] ?? 0) - (own ? 1 : 0));
      String? pick;
      if (support(text, own: true) == 0) {
        for (final y in votes.keys) {
          if (y == text || y.isEmpty || !_hangul(y.runes.first) || !_sharesJamo(text, y)) continue;
          if (votes[y]! < (votes[text] ?? 0) - 1e-9 || support(y, own: false) < 1) continue;
          if (pick == null || support(y, own: false) > support(pick, own: false)) pick = y;
        }
      }
      if (pick == null && !commonHangul(text)) {
        for (final y in votes.keys) {
          if (y.isEmpty || !commonHangul(y) || votes[y]! <= (votes[text] ?? 0) + 1e-9) continue;
          if (pick == null || votes[y]! > votes[pick]!) pick = y;
        }
      }
      if (pick != null) changes.add((l, pick));
    }
  }
  for (final (l, text) in changes) {
    l[3] = text;
  }
}

/// The note of local staff [local] that [s] sits right over (within [reach] page units): the
/// measure of [ws] it stands in and the note's onset, or a null onset where it sits over no
/// notehead. Only a measure whose notehead columns pair one to one with the staff's onsets tells
/// which onset a column is: elsewhere null.
(int, int?)? _noteUnder(List<MeasureRecord> written, List<int> ws, int local, PageSyllable s, double reach) {
  final wi = ws.where((wi) => written[wi].box[0] <= s.x && s.x < written[wi].box[2]).firstOrNull;
  if (wi == null) return null;
  final m = written[wi];
  final heads = m.headColumns[local] ?? const <double>[];
  final ticks = {
    for (final n in m.notes)
      if (n.staff == m.staves[local]) n.start,
  }.toList()..sort();
  if (heads.isEmpty || heads.length != ticks.length) return null;
  var best = 0;
  for (var i = 1; i < heads.length; i++) {
    if ((heads[i] - s.x).abs() < (heads[best] - s.x).abs()) best = i;
  }
  return (wi, (heads[best] - s.x).abs() <= reach ? ticks[best] : null);
}

/// Sets [MeasureRecord.lyrics] from the pages' OCR texts. [written] is in reading order with global
/// staves (parts applied); [pageTexts] gives each 0-based page's OCR texts.
void attachScanLyrics(List<MeasureRecord> written, List<Map> Function(int page) pageTexts) {
  final candidates = Map<List, Map<String, double>>.identity();
  // A verse is one line of words through the song: its ink, its script and its place among the
  // staff's lines of that ink and script. Numbered at the end (see below).
  final verses = <(String, bool, int), int>{};
  final bySystem = <(int, int), List<int>>{};
  for (var wi = 0; wi < written.length; wi++) {
    bySystem.putIfAbsent((written[wi].page, written[wi].system), () => []).add(wi);
  }
  final syllablesOf = {
    for (final page in {for (final m in written) m.page}) page: pageSyllables(pageTexts(page)),
  };
  _settleInks(syllablesOf.values);
  final units = syllablesOf.values.expand((v) => v), english = units.where((s) => !_hangul(s.text.runes.first)).length;
  final korean = units.length >= 100 && english < 0.1 * units.length;
  // Lines printed above their staff, each syllable on a note: (staff, [(measure, onset, syllable)]).
  final overhead = <(int, List<(int, int, PageSyllable)>)>[];
  for (final entry in bySystem.entries) {
    // Lines a staff's notes could not take, handed to the staff below: words printed between two
    // staves where the upper one rests are the lower one's (다시 일어서리 over a resting soprano).
    final handed = <int, List<List<PageSyllable>>>{};
    final ws = entry.value;
    final first = written[ws.first];
    final spans = first.staffSpans;
    if (spans == null || spans.isEmpty) continue;
    final syllables = _offHeads(syllablesOf[first.page]!, [for (final wi in ws) written[wi]]);
    if (syllables.isEmpty) continue;
    final left = ws.map((wi) => written[wi].box[0]).reduce(math.min);
    final right = ws.map((wi) => written[wi].box[2]).reduce(math.max);
    for (var local = 0; local < spans.length && local < first.staves.length; local++) {
      if (first.staves[local] < first.piano.length && first.piano[first.staves[local]]) continue;
      final top = spans[local][0], bottom = spans[local][1];
      final sp = (bottom - top) / 4;
      if (sp <= 0) continue;
      final limit = local + 1 < spans.length ? spans[local + 1][0] - 0.5 * sp : bottom + 9 * sp;
      // Onset columns: (estimated x, written measure, tick). A section mark can hand the staff to
      // another part mid-system, so each measure's own part takes its words.
      final cols = <(double, int, int)>[];
      for (final wi in ws) {
        final m = written[wi];
        final staff = m.staves[local];
        final held = _held(m, wi > 0 ? written[wi - 1] : null, staff);
        final onsets = {
          for (final n in m.notes)
            if (n.staff == staff && !held.contains(n.start)) n.start,
        };
        final x = _onsetColumns(m, staff, local, sp, first: wi == ws.first);
        for (final t in onsets.toList()..sort()) {
          cols.add((x[t]!, wi, t));
        }
      }
      // A staff with no notes in this system (the soprano resting) still reads the words under it:
      // they belong to the staff below (s25: 말씀의 검들고 between a silent staff and the next).
      final silent = cols.isEmpty;
      // One line: centers close, or boxes sharing most of their height (a tall syllable like 늘
      // has its center higher than its neighbours', and a stray mark read with a syllable (0광)
      // stretches its box).
      bool sameLine(PageSyllable a, PageSyllable b) {
        // Red words typed over black ones overlap them: inks apart, they are lines apart.
        if (a.ink != null && b.ink != null && a.ink != b.ink) return false;
        if ((a.y - b.y).abs() < 0.6 * sp) return true;
        final overlap = math.min(a.y + a.size / 2, b.y + b.size / 2) - math.max(a.y - a.size / 2, b.y - b.size / 2);
        return overlap > 0.4 * math.min(a.size, b.size);
      }

      // The lines of words read between page y [low] and [high], each syllable voted on by its readings.
      List<List<PageSyllable>> readLines(double low, double high) {
        final region = <PageSyllable>[];
        final tight = Map<PageSyllable, PageSyllable>.identity();
        final byReading = <int, List<PageSyllable>>{};
        for (final s in syllables) {
          if (s.y <= low || s.y >= high || s.x <= left - sp || s.x >= right + sp) continue;
          (byReading[s.reading] ??= []).add(s);
        }
        // OCR's character spans can sit half a syllable off in one reading (사 of 천군천사화답 spanned
        // where 화 is): matched by text against what earlier readings found, the reading is moved back
        // before it votes.
        List<PageSyllable> aligned(List<PageSyllable> read) {
          if (read.length < 2 || region.isEmpty) return read;
          final xs = [...read]..sort((a, b) => a.x.compareTo(b.x));
          final size = xs[xs.length ~/ 2].size;
          final near = [
            for (final o in region)
              if (o.x > xs.first.x - 2 * size && o.x < xs.last.x + 2 * size && xs.any((s) => sameLine(o, s))) o,
          ]..sort((a, b) => a.x.compareTo(b.x));
          final pairs = _lcsPairs([for (final s in xs) s.text], [for (final o in near) o.text]);
          if (pairs.length < 2 || pairs.length < 0.4 * xs.length) return read;
          final d = [for (final (i, j) in pairs) near[j].x - xs[i].x]..sort();
          final shift = d[d.length ~/ 2];
          if (shift.abs() < 0.2 * size || shift.abs() > 0.8 * size) return read;
          return [
            for (final s in read)
              PageSyllable(s.text, s.x + shift, s.y, s.size, s.reading, s.left + shift, s.right + shift, s.score, s.bar)
                ..others.addAll(s.others)
                ..ink = s.ink
                ..inkGuessed = s.inkGuessed,
          ];
        }

        for (final read in byReading.values) {
          for (final s in aligned(read)) {
            // Several readings cover one line: a syllable whose ink another reading already covers is
            // the same syllable, read again (maybe differently), and the first reading wins. Two equal
            // syllables side by side (우 우) cover different ink and both stay.
            bool same(PageSyllable o) {
              if (o.reading == s.reading || !sameLine(o, s)) return false;
              final overlap = math.min(o.right, s.right) - math.max(o.left, s.left);
              return overlap > 0.5 * math.min(o.right - o.left, s.right - s.left);
            }

            final first = region.where(same).firstOrNull;
            // A reading only guessed to be in color fills what the colored readings missed; where they
            // read the syllable, it does not vote (a band's 나 read sure over the red 다 read unsure).
            if (first != null && s.inkGuessed && s.ink != 'k' && !first.inkGuessed) continue;
            // OCR spreads a long text's characters unevenly now and then (시 spanned 945..1013, three
            // syllables wide): another reading of the same syllable in a span of its own size inside
            // that one places it, once all readings are in (its span still meets theirs).
            if (first != null &&
                first.text == s.text &&
                first.right - first.left > 1.5 * first.size &&
                s.right - s.left < 0.6 * (first.right - first.left) &&
                s.right - s.left < 1.5 * s.size &&
                s.x > first.left &&
                s.x < first.right) {
              tight.putIfAbsent(first, () => s);
            }
            if (first != null) {
              if (first.text != s.text) first.disputed = true;
              // Only a reading of the same ink votes: spans spread over a reading's box can put the
              // neighbour's syllable half over this one (여그대는 voting 대 for 그). The same syllable is the same ink.
              if (first.text == s.text ||
                  (first.x - s.x).abs() < 0.3 * math.max(first.right - first.left, s.right - s.left)) {
                first.votes.update(s.text, (v) => v + s.score, ifAbsent: () => s.score);
                first.others.addAll({s.text, ...s.others});
              }
              continue;
            }
            region.add(s..votes[s.text] = s.score);
          }
        }
        // The readings vote, by confidence; the first reading wins a tie (말씀 read 말 three times and
        // 많 once with low confidence).
        for (final s in region) {
          var best = s.text;
          for (final e in s.votes.entries) {
            if (e.value > s.votes[best]! + 1e-9) best = e.key;
          }
          s.text = best;
          if (best != 'I') s.bar = false;
        }
        for (final (i, s) in region.indexed) {
          final t = tight[s];
          if (t == null) continue;
          region[i] = PageSyllable(s.text, t.x, s.y, s.size, s.reading, t.left, t.right, s.score, s.bar)
            ..votes.addAll(s.votes)
            ..others.addAll(s.others)
            ..disputed = s.disputed
            ..ink = s.ink;
        }
        // One syllable spanned half a syllable apart by two readings (를 and 를 of 예수가 우리를) stands twice: where no
        // single reading has it twice there, and one that runs past both places has it once, it is one.
        bool printedTwice(PageSyllable a, PageSyllable b) {
          final low = math.min(a.x, b.x) - a.size, high = math.max(a.x, b.x) + a.size;
          var once = false;
          for (final read in byReading.values) {
            final line = read.where((o) => sameLine(o, a)).toList();
            final there = line.where((o) => o.text == a.text && o.x > low && o.x < high).length;
            if (there > 1) return true;
            once =
                once ||
                there == 1 &&
                    line.length > 1 &&
                    line.any((o) => o.left <= math.min(a.x, b.x) + 0.5 * a.size) &&
                    line.any((o) => o.right >= math.max(a.x, b.x) - 0.5 * a.size);
          }
          return !once;
        }

        double weightOf(PageSyllable s) => s.votes.values.fold(0.0, (a, b) => a + b);
        final twice = <PageSyllable>{};
        for (final (i, a) in region.indexed) {
          for (final b in region.skip(i + 1)) {
            if (twice.contains(a) || twice.contains(b) || a.text != b.text || !_hangul(a.text.runes.first)) continue;
            if ((a.x - b.x).abs() > 1.4 * math.max(a.size, b.size) || !sameLine(a, b) || printedTwice(a, b)) continue;
            final (kept, gone) = weightOf(b) > weightOf(a) ? (b, a) : (a, b);
            kept.others.addAll(gone.others);
            twice.add(gone);
          }
        }
        region.removeWhere(twice.contains);
        region.sort((a, b) => a.y.compareTo(b.y));
        // A reading whose box takes in more than its line (주님의 동산 boxed over two tightly stacked
        // verses) would chain the verses: a syllable joins a line it shares with a third of it.
        // Lines of another ink at the same height do not part a line: a syllable read in red over the
        // black English (ders) joins the black words on both sides of it, its center at their height.
        final lines = <List<PageSyllable>>[];
        for (final s in region) {
          final line = lines.reversed
              .where((l) => s.ink == null || _inkOf(l) == null || _inkOf(l) == s.ink)
              .firstOrNull;
          bool near(PageSyllable o) => identical(line, lines.last) ? sameLine(s, o) : (o.y - s.y).abs() < 0.6 * sp;
          if (line != null && line.where(near).length * 3 >= line.length) {
            line.add(s);
          } else {
            lines.add([s]);
          }
        }
        // A syllable or two read apart (a retry's box sits a little off the line, a second reading of
        // one syllable) that share a longer neighbouring line's height belong to it.
        for (var i = 0; i < lines.length; i++) {
          final small = lines[i];
          if (small.length > 2) continue;
          for (final j in [i - 1, i + 1]) {
            if (j < 0 || j >= lines.length || lines[j].length <= small.length) continue;
            // Where it sits on a syllable of the line that reads differently, it is a mark above or below.
            if (!small.every(
              (s) =>
                  lines[j].any((o) => sameLine(s, o)) &&
                  lines[j].every((o) => o.text == s.text || math.min(o.right, s.right) - math.max(o.left, s.left) <= 0),
            )) {
              continue;
            }
            lines[j].addAll(small);
            lines.removeAt(i--);
            break;
          }
        }
        return lines;
      }

      final lines = readLines(bottom + 0.3 * sp, limit);
      final fromAbove = handed.remove(local) ?? const <List<PageSyllable>>[];
      lines.insertAll(0, fromAbove);
      if (const String.fromEnvironment('LYRIC_DEBUG').isNotEmpty) {
        print(
          'LD p${first.page} sys${first.system} st$local sp${sp.toStringAsFixed(1)} ${lines.map((l) => l.map((s) => '${s.text}@${s.x.round()},${s.y.round()}/${s.size.round()}r${s.reading}${s.ink ?? '-'}[${s.left.round()},${s.right.round()}]${s.votes}').join(' ')).join(' | ')}',
        );
      }
      if (silent) {
        if (local + 1 < spans.length) {
          for (final l in lines) {
            if (!fromAbove.contains(l)) (handed[local + 1] ??= []).add(l);
          }
        }
        continue;
      }
      final placed = <(String, bool), int>{};
      // Inks of the Hangul lines placed under this staff.
      final ownInks = <String>{};
      // The x extents of the lines placed under this staff.
      final placedSpans = <(double, double)>[];
      for (final read in lines) {
        read.sort((a, b) => a.x.compareTo(b.x));
        bool latin(PageSyllable s) => !_hangul(s.text.runes.first);
        // On a page typed over in color, English pieces in a line of mostly Hangul are the printed words
        // under the typed ones, misread where the two overlap (Mile, Alds under 찬양하여라).
        if (read.any((s) => s.ink != null) && 2 * read.where((s) => !latin(s)).length > read.length) {
          read.removeWhere(latin);
        }
        // In a line of well-read Hangul, English pieces read once (drus, chu) and syllables read
        // once with OCR's least confidence (릉 쿵) are noise from marks beside the words.
        double weight(PageSyllable s) => s.votes.values.fold(0.0, (a, b) => a + b);
        // A weak reading right under a note is a syllable OCR found hard to read (•람), not noise.
        bool onNote(PageSyllable s) => cols.any((c) => (c.$1 - s.x).abs() < 0.5 * math.max(s.right - s.left, sp));
        final strong = read.where((s) => !latin(s) && weight(s) >= 0.5).length;
        // Likewise a Hangul syllable read once, weakly, among well-read English words (꺼 of 꺼hs.).
        final strongLatin = read.where((s) => latin(s) && !s.bar && weight(s) >= 0.5).length;
        final kept = strong < 3
            ? [
                for (final s in read)
                  if (strongLatin < 3 || latin(s) || weight(s) >= 0.8) s,
              ]
            : [
                for (final s in read)
                  if (!(latin(s) && weight(s) < 0.8) && (weight(s) >= 0.35 || onNote(s))) s,
              ];
        // A bar read alone is the word I only among English words and away from the barlines.
        final words = kept.where((s) => latin(s) && !s.bar).length;
        bool atBarline(PageSyllable s) =>
            ws.any((wi) => (written[wi].box[0] - s.x).abs() < sp || (written[wi].box[2] - s.x).abs() < sp);
        var line = [
          for (final s in kept)
            if (!s.bar || (words >= 2 && !atBarline(s))) ..._splitOverNotes(s, [for (final c in cols) c.$1]),
        ];
        if (line.isEmpty) continue;
        // In a song sung in Korean, one English piece alone in its row is a mark read as letters, unless it is a sound
        // choirs sing.
        if (korean && line.length == 1 && latin(line.single) && !_calls.contains(line.single.text.toLowerCase())) {
          continue;
        }
        // Onset x is only estimated: allow a wide reach and let the order do the work. Leaving a
        // syllable out costs far more than placing it a little off, so a line's syllables shift
        // along its notes rather than drop (measured on the lyric bench: 8.3% → 4.9% errors).
        final maxD = 10.0 * sp;
        // Barlines are found surely where onsets are not: a syllable sits inside its note's measure
        // (주 past the barline is the next measure's word, not this one's last eighth).
        List<(int, int)> alignLine(List<PageSyllable> line) => alignMonotone(line.length, cols.length, (i, c) {
          final x = line[i].x, box = written[cols[c].$2].box;
          if (x > box[2] + sp || x < box[0] - sp) return null;
          final d = (x - cols[c].$1).abs();
          return d > maxD ? null : d;
        }, skipA: 40.0 * sp);
        var al = alignLine(line);
        // A line most of whose syllables sit under no note is a direction or title, not lyrics; so is
        // a few words against a system full of notes (조금 느리게, 후렴, a composer's line).
        // Words sung only in part of the system (권능의 팔을 드셨네 under one measure, the rest
        // rests or another staff's) are lyrics too when they fill the notes they sit under.
        bool notWords(List<PageSyllable> line, List<(int, int)> al) {
          final under = cols.where((c) => c.$1 >= line.first.x - 2 * sp && c.$1 <= line.last.x + 2 * sp).length;
          // One or two syllables each right under its note (아 of 아멘 alone in a system) are words too.
          final onNotes =
              line.length <= 2 &&
              al.length == line.length &&
              al.every((p) => cols[p.$2].$1 > line[p.$1].left - sp && cols[p.$2].$1 < line[p.$1].right + sp);
          final fills = (line.length >= 3 && line.length >= 0.6 * under) || onNotes;
          return al.length < math.max(1, line.length * 0.5) || (line.length < 0.3 * cols.length && !fills);
        }

        // One or two syllables only one reading saw, and that with OCR's least confidence, are marks
        // misread (accents ≥ read as 긍).
        if (line.length <= 2 && line.every((s) => weight(s) < 0.4)) continue;
        // A second line between two sung staves whose syllables sit on the lower staff's notes (four
        // in five at least) and a third of them surely on none of this staff's, where the lower staff
        // has no words of its own under it, is the lower staff's (동산 저 아름다운 동산 over a tenor
        // whose words run a beat after the soprano's).
        if (local + 1 < spans.length &&
            !fromAbove.contains(read) &&
            !(first.staves[local + 1] < first.piano.length && first.piano[first.staves[local + 1]])) {
          final lowSp = (spans[local + 1][1] - spans[local + 1][0]) / 4;
          // Syllables on a note of staff [k], and those surely on none of its notes.
          (int, int) on(int k, double reach) {
            final notes = <(int, int)>{};
            var off = 0;
            for (final s in line) {
              final (wi, onset) = _noteUnder(written, ws, k, s, reach) ?? (0, -1);
              if (onset == null) off++;
              if (onset != null && onset >= 0) notes.add((wi, onset));
            }
            return (notes.length, off);
          }

          final (below, _) = on(local + 1, 0.6 * lowSp);
          final (mine, off) = on(local, 0.6 * sp);
          final lowLimit = local + 2 < spans.length
              ? spans[local + 2][0] - 0.5 * lowSp
              : spans[local + 1][1] + 9 * lowSp;
          final ownWords = syllables.where(
            (s) =>
                s.y > spans[local + 1][1] + 0.3 * lowSp &&
                s.y < lowLimit &&
                s.x >= line.first.left &&
                s.x <= line.last.right &&
                _hangul(s.text.runes.first) &&
                s.score >= 0.5,
          );
          // Only a line under one this staff already took there: its first line is its own words.
          final under = placedSpans.any(
            (p) => math.min(p.$2, line.last.x) - math.max(p.$1, line.first.x) >= 0.5 * (line.last.x - line.first.x),
          );
          if (under && below >= 2 && below >= 0.8 * line.length && 3 * off >= line.length && ownWords.isEmpty) {
            (handed[local + 1] ??= []).add(read);
            continue;
          }
        }
        // A line taken without its direction or strays places only the syllables its notes take.
        var rescued = false;
        if (notWords(line, al)) {
          // A direction printed on the words' line where this staff sings nothing (탬버린이나 쉐이커
          // 같은 타악기 사용 after 평안 얻으리라) is judged apart: the words over the staff's notes stay its own.
          final singing = {for (final c in cols) c.$2};
          bool sung(PageSyllable s) =>
              singing.contains(ws.firstWhere((wi) => s.x < written[wi].box[2], orElse: () => ws.last));
          // So is a weak syllable read far past either end of the line (이 of a tie's dots, ten notes on):
          // a mark, not a word, it would stretch the line over notes the words do not fill.
          bool stray(int i) {
            if (line.length < 3 || weight(line[i]) >= 0.8) return false;
            final gap = i == 0
                ? line[1].x - line[0].x
                : i == line.length - 1
                ? line[i].x - line[i - 1].x
                : 0.0;
            return gap > 10 * sp;
          }

          final own = [
            for (final (i, s) in line.indexed)
              if (sung(s) && !stray(i)) s,
          ];
          final rest = [
            for (final s in line)
              if (!sung(s)) s,
          ];
          final ownAl = own.isNotEmpty && own.length < line.length ? alignLine(own) : null;
          // Words beside a direction are this staff's only where the staff below sings none of their
          // notes with it (나와함 between two staves singing one rhythm stays with the line, for the
          // staff below); without a direction, three syllables at least.
          final lower =
              local + 1 < spans.length &&
              !(first.staves[local + 1] < first.piano.length && first.piano[first.staves[local + 1]]);
          bool shared((int, int) p) {
            final (_, wi, onset) = cols[p.$2];
            return lower && written[wi].notes.any((n) => n.staff == written[wi].staves[local + 1] && n.start == onset);
          }

          final keep =
              ownAl != null &&
              !notWords(own, ownAl) &&
              (rest.isEmpty ? own.length >= 3 : own.length >= 2 && !ownAl.any(shared));
          if (!keep) {
            if (local + 1 < spans.length && !fromAbove.contains(read)) (handed[local + 1] ??= []).add(read);
            continue;
          }
          if (rest.isNotEmpty && local + 1 < spans.length && !fromAbove.contains(read)) {
            (handed[local + 1] ??= []).add(rest);
          }
          line = own;
          al = ownAl;
          rescued = true;
        }
        final inks = <String, int>{};
        for (final s in line) {
          if (s.ink case final ink?) inks.update(ink, (n) => n + 1, ifAbsent: () => 1);
        }
        final ink = inks.isEmpty ? 'k' : inks.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
        final hangul = line.where((s) => !latin(s)).length * 2 >= line.length;
        final nth = placed.update((ink, hangul), (n) => n + 1, ifAbsent: () => 1);
        if (hangul) ownInks.add(ink);
        placedSpans.add((line.first.x, line.last.x));
        final verse = verses.putIfAbsent((ink, hangul, nth), () => verses.length + 1);
        // A syllable no note took that sits on a placed syllable of another reading is a second
        // reading of that one: it does not wait, and where it reads differently the placed one is
        // in doubt. Two equal syllables side by side in one reading (우 우) are both kept.
        final taken = {for (final (i, _) in al) i};
        final echoes = <int>{};
        for (var i = 0; i < line.length; i++) {
          if (taken.contains(i)) continue;
          final s = line[i];
          for (final j in taken) {
            final o = line[j];
            if (o.reading == s.reading || (o.x - s.x).abs() >= 0.6 * math.max(o.size, s.size)) continue;
            echoes.add(i);
            if (o.text != s.text) o.disputed = true;
            break;
          }
        }
        for (final (i, c) in al) {
          final (_, wi, onset) = cols[c];
          final staff = written[wi].staves[local];
          final entry = [staff, onset, verse, line[i].text];
          written[wi].lyrics.add(entry);
          candidates[entry] = {for (final o in line[i].others) o: 0.0, ...line[i].votes};
          // OCR's own doubt: readings that disagree, or its lowest confidence. How far a syllable
          // sits from its note's estimated x told nothing on the bench, so it is not used.
          final s = line[i];
          final why = s.disputed ? 'disputed' : (s.score < 0.4 ? 'unsure' : null);
          if (why != null) written[wi].lyricDoubts.add([staff, onset, verse, why]);
        }
        // Syllables no note took wait in the measure they sit under, for a note added in review.
        for (var i = 0; i < line.length; i++) {
          if (rescued || taken.contains(i) || echoes.contains(i)) continue;
          final x = line[i].x;
          final wi = ws.firstWhere((wi) => x < written[wi].box[2], orElse: () => ws.last);
          final box = written[wi].box;
          final at = ((x - box[0]) / math.max(1e-6, box[2] - box[0])).clamp(0.0, 1.0);
          written[wi].waitingLyrics.add([written[wi].staves[local], verse, line[i].text, (at * 1000).round() / 1000]);
        }
      }
      // Words printed above the staff where no staff above sings (우 우 over the soprano, 찬양 over a
      // voice whose own words run below): a line of Hangul whose syllables sit right over this
      // staff's noteheads, one each.
      final over = local == 0 || (first.staves[local - 1] < first.piano.length && first.piano[first.staves[local - 1]]);
      if (over) {
        var low = local > 0 ? spans[local - 1][1] + 0.5 * sp : top - 4.5 * sp;
        // Not the words of the system above it on the page.
        final previous = written.where((m) => m.page == first.page && m.system == first.system - 1).firstOrNull;
        final last = previous?.staffSpans?.lastOrNull;
        if (local == 0 && previous != null && last != null) {
          final lastSung = !(previous.staves.last < previous.piano.length && previous.piano[previous.staves.last]);
          low = math.max(low, last[1] + (lastSung ? 9 : 0.5) * (last[1] - last[0]) / 4);
        }
        for (final line in readLines(math.max(low, top - 4.5 * sp), top - 0.5 * sp)) {
          final hangul = [
            for (final s in line..sort((a, b) => a.x.compareTo(b.x)))
              if (_hangul(s.text.runes.first)) s,
          ];
          final on = <(int, int, PageSyllable)>[];
          for (final s in hangul) {
            final (wi, onset) = _noteUnder(written, ws, local, s, 0.6 * sp) ?? (0, null);
            // Not a note only held on from a tie (no syllable is sung there), nor one taken already.
            if (onset == null || !cols.any((c) => c.$2 == wi && c.$3 == onset)) continue;
            if (on.any((o) => o.$1 == wi && o.$2 == onset)) continue;
            on.add((wi, onset, s));
          }
          // Two syllables at least, nearly all of the line on notes, in the ink of the staff's own
          // words and no bigger than words are printed: not a mark, a title or handwriting (3절), nor a
          // direction (표정과 동작을 자유스럽고…).
          final inks = <String, int>{};
          for (final s in hangul) {
            inks.update(s.ink ?? 'k', (n) => n + 1, ifAbsent: () => 1);
          }
          final ink = inks.isEmpty ? 'k' : inks.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
          final ok =
              on.length >= 2 &&
              on.length >= 0.75 * hangul.length &&
              npMedianOf([for (final o in on) o.$3.size]) < 4 * sp &&
              on.any((o) => o.$3.votes.values.fold(0.0, (a, b) => a + b) >= 0.5) &&
              (ownInks.isEmpty || ownInks.contains(ink));
          if (ok) overhead.add((local, on));
        }
      }
    }
  }
  _renumberVerses(written, verses);
  // A line above its staff takes the first verse that has no words on that staff in its measures,
  // so the verses already numbered keep their numbers. A line repeating the words already on its
  // notes is the same words printed twice (한 사람 over and under), not a second line.
  for (final (local, on) in overhead) {
    bool mine(int wi, List l) => l[0] == written[wi].staves[local];
    if (on.any((o) => written[o.$1].lyrics.any((l) => mine(o.$1, l) && l[1] == o.$2 && l[3] == o.$3.text))) continue;
    var verse = 1;
    while (on.any((o) => written[o.$1].lyrics.any((l) => mine(o.$1, l) && l[2] == verse))) {
      verse++;
    }
    for (final (wi, onset, s) in on) {
      final staff = written[wi].staves[local];
      final entry = [staff, onset, verse, s.text];
      written[wi].lyrics.add(entry);
      candidates[entry] = {for (final o in s.others) o: 0.0, ...s.votes};
      final why = s.disputed ? 'disputed' : (s.score < 0.4 ? 'unsure' : null);
      if (why != null) written[wi].lyricDoubts.add([staff, onset, verse, why]);
    }
  }
  _repeatedWords(written, candidates);
  _partsAgree(written);
}

/// Verse numbers in the order a Korean choir means to sing them: Korean lines before English ones
/// (an English song printed with Korean words is sung in Korean, so its 1절 plays first), then by
/// place in the staff, top first. Among lines at one place, words written in color come first:
/// they were typed over the printed ones for this choir (Korean in red over a pronunciation line).
/// Lines of a few syllables (a stray direction) go last, so they never take verse 1 from the words.
void _renumberVerses(List<MeasureRecord> written, Map<(String, bool, int), int> verses) {
  final count = <int, int>{};
  for (final m in written) {
    for (final l in m.lyrics) {
      count.update(l[2] as int, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  final most = count.values.fold(0, math.max);
  final keys = verses.keys.toList();
  int rank((String, bool, int) k) {
    final n = count[verses[k]] ?? 0;
    return n < 0.2 * most ? 1 : 0;
  }

  keys.sort((a, b) {
    var by = rank(a).compareTo(rank(b));
    if (by == 0) by = (a.$2 ? 0 : 1).compareTo(b.$2 ? 0 : 1);
    if (by == 0) by = a.$3.compareTo(b.$3);
    if (by == 0) by = (a.$1 == 'k' ? 1 : 0).compareTo(b.$1 == 'k' ? 1 : 0);
    if (by == 0) by = (count[verses[b]] ?? 0).compareTo(count[verses[a]] ?? 0);
    return by != 0 ? by : verses[a]!.compareTo(verses[b]!);
  });
  final to = {for (final (i, k) in keys.indexed) verses[k]!: i + 1};
  for (final m in written) {
    for (final l in [...m.lyrics, ...m.lyricDoubts]) {
      l[2] = to[l[2]] ?? l[2];
    }
    for (final w in m.waitingLyrics) {
      w[1] = to[w[1]] ?? w[1];
    }
  }
}
