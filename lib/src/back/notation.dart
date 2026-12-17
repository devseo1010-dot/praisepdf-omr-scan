/// raster.py's token and measure logic: homr symbols to events, events to notes, staves reconciled
/// with the detected barlines. No images here.
library;

import '../types.dart';
import 'py_num.dart';

const _steps = {'C': 0, 'D': 2, 'E': 4, 'F': 5, 'G': 7, 'A': 9, 'B': 11};
const _lift = {'#': 1, '##': 2, 'b': -1, 'bb': -2, 'N': 0, '_': 0};
const _values = {
  'breve': 3840,
  'whole': 1920,
  'half': 960,
  'quarter': 480,
  'eighth': 240,
  'sixteenth': 120,
  'thirty_second': 60,
  'sixty_fourth': 30,
  '1': 1920,
  '2': 960,
  '4': 480,
  '8': 240,
  '16': 120,
  '32': 60,
  '64': 30,
  // Kern-style tuplet values: 3 = triplet half, 6 = triplet quarter, 12 = triplet eighth.
  '3': 640, '6': 320, '12': 160, '24': 80, '48': 40,
};
const _keys = {
  'CM': 0,
  'GM': 1,
  'DM': 2,
  'AM': 3,
  'EM': 4,
  'BM': 5,
  'F#M': 6,
  'C#M': 7,
  'FM': -1,
  'BbM': -2,
  'EbM': -3,
  'AbM': -4,
  'DbM': -5,
  'GbM': -6,
  'CbM': -7,
};
final _durationRe = RegExp(r'^(?:note|rest)[-_]([a-z_0-9]+)(\.*)(³?)$');
final _midiRe = RegExp(r'^([A-G])(-?\d)');
final _intRe = RegExp(r'^-?\d+$');

/// Ticks for a homr rhythm token such as note_8, note-quarter., rest_2³; null for grace notes.
int? duration(String rhythm) {
  final m = _durationRe.firstMatch(rhythm);
  if (m == null || !_values.containsKey(m[1])) return null;
  var base = _values[m[1]]!;
  var d = base;
  for (var i = 0; i < m[2]!.length; i++) {
    base ~/= 2;
    d += base;
  }
  return m[3]!.isNotEmpty ? d * 2 ~/ 3 : d;
}

int? midi(String pitch, String lift) {
  final m = _midiRe.firstMatch(pitch);
  if (m == null) return null;
  return 12 * (int.parse(m[2]!) + 1) + _steps[m[1]]! + (_lift[lift] ?? 0);
}

/// One event of a measure: a note or rest, or the [chord] link joining the next event to the last.
class Ev {
  final int? pitch; // null for rests
  final int dur;
  final String slur;
  final int? writtenStep;

  /// A staccato dot on this note or, for the first note of a chord, on the whole chord.
  final bool staccato;
  const Ev(this.pitch, this.dur, this.slur, [this.writtenStep, this.staccato = false]);
  static const chord = Ev(null, -1, '');
  bool get isChord => identical(this, chord);

  /// This event with another length.
  Ev withDur(int d) => Ev(pitch, d, slur, writtenStep, staccato);
}

class NoteOut {
  int pitch;
  int start;
  int duration;
  final String slur;
  int staff = 0;
  bool tie = false;
  final int? writtenStep;
  bool staccato;
  NoteOut(this.pitch, this.start, this.duration, this.slur, [this.writtenStep, this.staccato = false]);
}

class ParsedStaff {
  final List<List<Ev>> measures;
  final String? clef;
  final int? key;
  final List<int?> measureKeys;
  // Events retain their key when missing barlines are repaired by splitting the stream.
  final Map<Ev, int?> eventKeys;
  final List<String?> closingBarlines;
  final Set<int> openingRepeats;

  /// [clef] is the last clef read, as raster.py keeps it for the whole staff; [measureClefs] the
  /// clef in effect where each measure starts. A clef changes only the notes after it, whose
  /// pitches the model already read in that clef (주님의 아파하심으로 p7: a treble clef before the
  /// last chord made the whole bass staff treble).
  final List<String?> measureClefs;
  String? clefAt(int measure) => measure < measureClefs.length ? measureClefs[measure] ?? clef : clef;

  /// The clef the staff opens with, which names what kind of staff it is.
  String? get staffClef => clefAt(0);
  const ParsedStaff(
    this.measures,
    this.clef,
    this.key, [
    this.measureKeys = const [],
    this.eventKeys = const {},
    this.closingBarlines = const [],
    this.openingRepeats = const {},
    this.measureClefs = const [],
  ]);
  int? keyAt(int measure) {
    if (measure < measures.length) {
      for (final event in measures[measure]) {
        if (!event.isChord && eventKeys.containsKey(event)) return eventKeys[event];
      }
    }
    return measure < measureKeys.length ? measureKeys[measure] : key;
  }
}

const _barlines = {'barline', 'doublebarline', 'bolddoublebarline', 'repeatStart', 'repeatEnd'};

bool isMeasureBarline(String rhythm) => _barlines.contains(rhythm);

int? keySignature(String rhythm) {
  if (!rhythm.startsWith('keySignature')) return null;
  final separator = rhythm.startsWith('keySignature_') ? '_' : '-';
  final at = rhythm.indexOf(separator);
  if (at < 0) throw FormatException('key signature token', rhythm);
  final k = rhythm.substring(at + 1);
  return _keys[k] ?? (_intRe.hasMatch(k) ? int.parse(k) : 0);
}

/// Splits one staff's symbols at barlines into events.
ParsedStaff tokensToMeasures(List<StaffSymbol> symbols) {
  final measures = <List<Ev>>[];
  var cur = <Ev>[];
  String? clef, currentClef;
  int? key;
  var skipChord = false;
  final measureKeys = <int?>[];
  final measureClefs = <String?>[];
  final eventKeys = <Ev, int?>{};
  int? currentKey;
  var octaveShift = 0; // an 8va/8vb line (model 617) moves notes until its stop or the staff's end
  final closing = <String?>[];
  final opening = <int>{};
  for (final s in symbols) {
    final r = s.rhythm;
    if (_barlines.contains(r)) {
      if (r == 'repeatStart') opening.add(cur.isEmpty ? measures.length : measures.length + 1);
      closing.add(r);
      measures.add(cur);
      measureKeys.add(currentKey);
      measureClefs.add(currentClef);
      cur = [];
      currentKey = key;
      currentClef = clef;
    } else if (r.startsWith('octaveShift')) {
      octaveShift = switch (r) {
        'octaveShift_8va' => 12,
        'octaveShift_8vb' => -12,
        _ => 0,
      };
    } else if (r.startsWith('clef')) {
      clef = r;
      if (cur.isEmpty) currentClef = r;
    } else if (r.startsWith('keySignature')) {
      key = keySignature(r);
      if (cur.isEmpty) currentKey = key;
    } else if (r == 'chord') {
      if (skipChord) {
        skipChord = false; // the chord link of a dropped grace note
      } else {
        cur.add(Ev.chord);
      }
    } else if (r.startsWith('note') || r.startsWith('rest')) {
      final d = duration(r);
      if (d == null) {
        // Grace notes: drop them with the chord links that join them.
        if (cur.isNotEmpty && cur.last.isChord) cur.removeLast();
        skipChord = true;
        continue;
      }
      skipChord = false;
      final written = _midiRe.firstMatch(s.pitch);
      final step = written == null ? null : 7 * int.parse(written[2]!) + 'CDEFGAB'.indexOf(written[1]!);
      final pitch = r.startsWith('note') ? midi(s.pitch, s.lift) : null;
      final event = Ev(pitch == null ? null : pitch + octaveShift, d, s.slur, step, pitch != null && s.staccato);
      cur.add(event);
      eventKeys[event] = key;
    }
  }
  if (cur.isNotEmpty) {
    measures.add(cur);
    measureKeys.add(currentKey);
    measureClefs.add(currentClef);
  }
  return ParsedStaff(measures, clef, key, measureKeys, eventKeys, closing, opening, measureClefs);
}

/// The [tokensToMeasures] indexes of the measures that open with a printed time signature.
Set<int> meterChanges(List<StaffSymbol> symbols) {
  final out = <int>{};
  var measure = 0;
  var started = false;
  for (final s in symbols) {
    final r = s.rhythm;
    if (_barlines.contains(r)) {
      measure++;
      started = false;
    } else if (r.startsWith('timeSignature') && !started) {
      out.add(measure);
    } else if (r.startsWith('note') || r.startsWith('rest')) {
      started = true;
    }
  }
  return out;
}

typedef NoteGroup = (int, List<NoteOut>);

/// Event stream to notes, summed length and note groups. Symbols joined by a chord link start
/// together, each keeping its own length; time then moves on by the shortest of them, as homr's
/// own MusicXML writer does.
(List<NoteOut>, int, List<NoteGroup>) eventsToNotes(List<Ev> events, [int? length, bool heldVoice = false]) {
  final groups = <List<Ev>>[];
  var chordNext = false;
  for (final e in events) {
    if (e.isChord) {
      chordNext = true;
      continue;
    }
    if (chordNext && groups.isNotEmpty) {
      groups.last.add(e);
    } else {
      groups.add([e]);
    }
    chordNext = false;
  }
  final advances = [for (final g in groups) g.map((e) => e.dur).reduce((a, b) => a < b ? a : b)];
  var overflow = length != null && length != 0 ? advances.fold(0, (a, b) => a + b) - length : 0;
  const triplet = {640, 320, 160, 80};
  if (overflow > 0) {
    // homr reads one note of a triplet as a plain value: next to triplet notes, a note whose plain
    // value overflows by exactly a third is the missing triplet member.
    for (var i = 0; i < advances.length; i++) {
      final a = advances[i], t = a * 2 ~/ 3;
      final near = [
        for (final j in [i - 1, i + 1])
          if (j >= 0 && j < advances.length) advances[j],
      ];
      if (!triplet.contains(a) && triplet.contains(t) && a - t == overflow && near.contains(t)) {
        groups[i] = [for (final e in groups[i]) e.withDur(e.dur * 2 ~/ 3)];
        advances[i] = t;
        overflow = 0;
        break;
      }
    }
  }
  if (overflow > 0 && heldVoice) {
    // homr puts two voices' first notes in one chord and lists the voices' next notes one after the
    // other (Joy to the World m027: dotted-quarter chord with a quarter, the lower voice's next
    // quarter, then the upper voice's eighth). The note that follows the held note starts where it
    // ends: the group before it gives up the overflow.
    final starts = [0];
    for (final a in advances) {
      starts.add(starts.last + a);
    }
    final held = [
      for (var i = 0; i < groups.length; i++)
        if (groups[i].map((e) => e.dur).reduce((a, b) => a > b ? a : b) > advances[i]) i,
    ].firstOrNull;
    if (held != null) {
      final end = starts[held] + groups[held].map((e) => e.dur).reduce((a, b) => a > b ? a : b);
      for (var k = held + 2; k < groups.length; k++) {
        if (starts[k] - overflow == end && advances[k - 1] > overflow) {
          advances[k - 1] -= overflow;
          overflow = 0;
          break;
        }
      }
    }
  }
  if (overflow > 0) {
    // homr writes a second voice after the first: a long note held under moving notes comes out as
    // if they followed it. Let the longest note overlap the notes after it.
    var i = 0;
    for (var j = 1; j < advances.length; j++) {
      if (advances[j] > advances[i]) i = j;
    }
    if (advances[i] > overflow) advances[i] -= overflow;
  }
  final out = <NoteOut>[];
  final noteGroups = <NoteGroup>[];
  var t = 0;
  for (var i = 0; i < groups.length; i++) {
    final group = <NoteOut>[];
    // homr marks a chord's staccato on its first note; the dot belongs to the whole chord.
    final staccato = groups[i].any((e) => e.staccato);
    for (final e in groups[i]) {
      if (e.pitch != null) {
        final note = NoteOut(e.pitch!, t, e.dur, e.slur, e.writtenStep, staccato);
        out.add(note);
        group.add(note);
      }
    }
    noteGroups.add((t, group));
    t += advances[i];
  }
  return (out, t, noteGroups);
}

int measureTotal(List<Ev> events) => eventsToNotes(events).$2;

/// Split one measure's event stream where its time reaches [at]; null if no group starts there.
(List<Ev>, List<Ev>)? splitEvents(List<Ev> events, int at) {
  var t = 0, i = 0;
  var chordNext = false;
  int? groupMin;
  while (i < events.length) {
    final e = events[i];
    if (e.isChord) {
      chordNext = true;
      i++;
      continue;
    }
    if (!chordNext) {
      if (groupMin != null) t += groupMin;
      if (t == at) return (events.sublist(0, i), events.sublist(i));
      if (t > at) return null;
      groupMin = e.dur;
    } else {
      groupMin = groupMin! < e.dur ? groupMin : e.dur;
    }
    chordNext = false;
    i++;
  }
  return null;
}

/// A courtesy key or time signature after a system's last barline is often read with a barline
/// after it, which closes an empty measure. When the staves with the most measures all end in an
/// empty one and the rest have one fewer, the staves without that measure; null when there is none.
/// On a staff that rests through the system the model may also invent one more whole rest there
/// (주님의 아파하심으로 p5): a lone rest counts as empty while another staff's extra measure is empty.
List<ParsedStaff>? dropCourtesyMeasure(List<ParsedStaff> perStaff) {
  if (perStaff.isEmpty) return null;
  final most = perStaff.map((s) => s.measures.length).reduce((a, b) => a > b ? a : b);
  if (most < 2) return null;
  var empty = false;
  for (final s in perStaff) {
    final count = s.measures.length;
    if (count != most) {
      if (count != most - 1) return null;
      continue;
    }
    final last = s.measures.last;
    if (last.isEmpty) {
      empty = true;
    } else if (last.length != 1 || last.single.pitch != null) {
      return null;
    }
  }
  if (!empty) return null;
  return [
    for (final s in perStaff)
      s.measures.length < most
          ? s
          : ParsedStaff(
              s.measures.sublist(0, most - 1),
              s.clef,
              s.key,
              s.measureKeys.length < most ? s.measureKeys : s.measureKeys.sublist(0, most - 1),
              s.eventKeys,
              s.closingBarlines.length < most ? s.closingBarlines : s.closingBarlines.sublist(0, most - 1),
              s.openingRepeats.where((i) => i < most - 1).toSet(),
              s.measureClefs.length < most ? s.measureClefs : s.measureClefs.sublist(0, most - 1),
            ),
  ];
}

/// homr often reads a repeat or double barline as no barline at all. When some staves have one
/// measure per detected barline and others fewer, split the others' merged measures at the
/// reference staves' measure lengths.
List<ParsedStaff> splitMergedMeasures(List<ParsedStaff> perStaff, int n, {bool repairMergedPickup = false}) {
  final pickupCount = repairMergedPickup ? _mergedPickupCount(perStaff, n) : null;
  n = pickupCount ?? n;
  final ref = [
    for (final s in perStaff)
      if (s.measures.length == n) s.measures,
  ];
  if (ref.isEmpty) return splitLongMeasures(perStaff, n);
  final lengths = [
    for (var i = 0; i < n; i++) npMedian([for (final m in ref) measureTotal(m[i])]).toInt(),
  ];
  final following = lengths.skip(1).toSet();
  final commonLength = pickupCount != null && following.length == 1 ? following.single : null;
  final out = <ParsedStaff>[];
  for (final s in perStaff) {
    if (s.measures.length >= n) {
      out.add(s);
      continue;
    }
    final fixed = <List<Ev>>[];
    final keys = <int?>[];
    final clefs = <String?>[];
    final closing = <String?>[];
    final opening = <int>{};
    var i = 0;
    for (var j = 0; j < s.measures.length; j++) {
      if (s.openingRepeats.contains(j)) opening.add(fixed.length);
      var m = s.measures[j];
      var total = measureTotal(m);
      while (i + 1 < n && fixed.length + (s.measures.length - j) < n) {
        var at = lengths[i];
        // Two or more measures read as one (barlines lost: s28's 3/4 staff with nine beats before
        // its first barline): the run of reference lengths from here adds up to it.
        var run = lengths[i];
        var merged = false;
        for (var k = i + 1; k < n && run < total && (repairMergedPickup || k == i + 1); k++) {
          run += lengths[k];
          if (run == total) merged = true;
        }
        if (!merged) {
          // A misread pickup in a reference staff need not have the same head length.
          // The full bar after it must still agree, and the head must end at an event.
          if (i != 0 ||
              commonLength == null ||
              lengths.first >= commonLength ||
              total <= commonLength ||
              total >= 2 * commonLength) {
            break;
          }
          at = total - commonLength;
        }
        final parts = splitEvents(m, at);
        if (parts == null) break;
        fixed.add(parts.$1);
        closing.add(null);
        keys.add(s.keyAt(j));
        clefs.add(s.clefAt(j));
        m = parts.$2;
        total -= at;
        i++;
      }
      fixed.add(m);
      closing.add(j < s.closingBarlines.length ? s.closingBarlines[j] : null);
      keys.add(s.keyAt(j));
      clefs.add(s.clefAt(j));
      i++;
    }
    out.add(ParsedStaff(fixed, s.clef, s.key, keys, s.eventKeys, closing, opening, clefs));
  }
  return out;
}

int? _mergedPickupCount(List<ParsedStaff> perStaff, int n) {
  final counts = perStaff.map((s) => s.measures.length).toSet().toList()..sort();
  if (counts.length != 2 || counts.first < 1 || counts.last != counts.first + 1 || counts.last > n + 1) {
    return null;
  }
  final expanded = perStaff.where((s) => s.measures.length == counts.last).toList();
  final merged = perStaff.where((s) => s.measures.length == counts.first).toList();
  final following = {
    for (final s in expanded)
      for (final m in s.measures.skip(1)) measureTotal(m),
  };
  if (following.length != 1) return null;
  final common = following.single;
  if (common <= 0 ||
      expanded.any((s) {
        final head = measureTotal(s.measures.first);
        return head <= 0 || head >= common;
      }))
    return null;
  final valid = merged.every((s) {
    final first = s.measures.first;
    final head = measureTotal(first) - common;
    return head > 0 && head < common && splitEvents(first, head) != null;
  });
  return valid ? counts.last : null;
}

/// No staff has a measure per detected barline: every staff missed the same barline. Split each
/// staff's overlong measures at the system's usual measure length, all staves or none.
List<ParsedStaff> splitLongMeasures(List<ParsedStaff> perStaff, int n) {
  final totals = [
    for (final s in perStaff)
      for (final m in s.measures) measureTotal(m),
  ];
  if (totals.isEmpty || perStaff.any((s) => s.measures.length >= n)) return perStaff;
  final counts = <int, int>{};
  for (final t in totals) {
    counts.update(t, (c) => c + 1, ifAbsent: () => 1);
  }
  // Most frequent; among those the shortest.
  int? typical;
  counts.forEach((t, c) {
    if (typical == null || c > counts[typical]! || (c == counts[typical]! && t < typical!)) typical = t;
  });
  final out = <ParsedStaff>[];
  for (final s in perStaff) {
    final measures = [...s.measures];
    final keys = [for (var i = 0; i < measures.length; i++) s.keyAt(i)];
    final clefs = [for (var i = 0; i < measures.length; i++) s.clefAt(i)];
    final closing = [
      for (var i = 0; i < measures.length; i++) i < s.closingBarlines.length ? s.closingBarlines[i] : null,
    ];
    var opening = {...s.openingRepeats};
    final missing = n - measures.length;
    for (var r = 0; r < missing; r++) {
      var longest = 0;
      var total = measureTotal(measures[0]);
      for (var i = 1; i < measures.length; i++) {
        final t = measureTotal(measures[i]);
        if (t > total) {
          total = t;
          longest = i;
        }
      }
      if (total <= typical!) return perStaff;
      // The measure after the missed barline usually keeps the system's length.
      final parts = splitEvents(measures[longest], total - typical!) ?? splitEvents(measures[longest], typical!);
      if (parts == null) return perStaff;
      measures.replaceRange(longest, longest + 1, [parts.$1, parts.$2]);
      keys.insert(longest + 1, keys[longest]);
      clefs.insert(longest + 1, clefs[longest]);
      closing.insert(longest, null);
      opening = {for (final i in opening) i > longest ? i + 1 : i};
    }
    out.add(ParsedStaff(measures, s.clef, s.key, keys, s.eventKeys, closing, opening, clefs));
  }
  return out;
}

/// Reconcile detected boxes with the consensus homr count and measure durations.
List<(double, double)> measureBoxes(double left, List<double> bars, List<ParsedStaff> perStaff, {int? measureCount}) {
  final n = bars.length;
  final counts = <int, int>{};
  for (final s in perStaff) {
    counts.update(s.measures.length, (c) => c + 1, ifAbsent: () => 1);
  }
  // Most staves agree; on a tie the count equal to the barlines, then the larger count.
  int? k;
  counts.forEach((count, votes) {
    if (k == null) {
      k = count;
      return;
    }
    final best = counts[k]!;
    if (votes != best) {
      if (votes > best) k = count;
    } else if ((count == n) != (k == n)) {
      if (count == n) k = count;
    } else if (count > k!) {
      k = count;
    }
  });
  k = measureCount ?? k;
  final starts = [left, ...bars.take(n > 0 ? n - 1 : 0)];
  final boxes = [for (var i = 0; i < n; i++) (starts[i], bars[i])];
  if (k == n) return boxes;
  if (k == 0) return [];
  final agreeing = [
    for (final s in perStaff)
      if (s.measures.length == k) s.measures,
  ];
  final durations = [
    for (var i = 0; i < k!; i++) npMedian([for (final m in agreeing) measureTotal(m[i])]),
  ];
  final widths = [for (final (x0, x1) in boxes) x1 - x0];
  if (k! < n) {
    final ends = [for (final stop in _partition(widths, durations)) bars[stop - 1]];
    return [for (var i = 0; i < ends.length; i++) (i == 0 ? left : ends[i - 1], ends[i])];
  }
  final stops = _partition(durations, widths);
  final result = <(double, double)>[];
  var start = 0;
  for (var b = 0; b < boxes.length; b++) {
    final (x0, x1) = boxes[b];
    final stop = stops[b];
    var weights = durations.sublist(start, stop);
    var total = pySum(weights);
    if (total == 0) {
      weights = List.filled(weights.length, 1.0);
      total = weights.length.toDouble();
    }
    var previous = x0;
    var elapsed = 0.0;
    for (var i = 0; i < weights.length; i++) {
      elapsed += weights[i];
      final end = i == weights.length - 1 ? x1 : x0 + (x1 - x0) * elapsed / total;
      result.add((previous, end));
      previous = end;
    }
    start = stop;
  }
  return result;
}

/// Partition consecutive values into nonempty groups matching target proportions; returns each
/// group's end index.
List<int> _partition(List<double> values, List<double> targets) {
  var total = pySum(values);
  final shares = total != 0 ? [for (final v in values) v / total] : List.filled(values.length, 1 / values.length);
  total = pySum(targets);
  final targetShares = total != 0
      ? [for (final t in targets) t / total]
      : List.filled(targets.length, 1 / targets.length);
  final prefix = [0.0];
  for (final share in shares) {
    prefix.add(prefix.last + share);
  }
  final memo = <int, (double, List<int>)>{};
  (double, List<int>) best(int start, int group) {
    if (group == targets.length) return start == values.length ? (0.0, const []) : (double.infinity, const []);
    return memo[start * (targets.length + 1) + group] ??= () {
      (double, List<int>)? pick;
      for (var stop = start + 1; stop < values.length - (targets.length - group - 1) + 1; stop++) {
        final (tail, stops) = best(stop, group + 1);
        final cost = (prefix[stop] - prefix[start] - targetShares[group]).abs() + tail;
        if (pick == null || cost < pick.$1) pick = (cost, [stop, ...stops]);
      }
      return pick!;
    }();
  }

  return best(0, 0).$2;
}

/// [symbols] with the signature read in or after measure [from] put right to [key]: the notes the reader altered for the
/// signature it took it for follow the right one. Pitches in [kept] stay as read.
List<StaffSymbol> withKeyFrom(List<StaffSymbol> symbols, int from, int key, {Set<String> kept = const {}}) {
  int lift(int key, String letter) => key > 0 && 'FCGDAEB'.substring(0, key.clamp(0, 7)).contains(letter)
      ? 1
      : key < 0 && 'BEADGCF'.substring(0, (-key).clamp(0, 7)).contains(letter)
      ? -1
      : 0;
  var measure = 0;
  int? read;
  final out = <StaffSymbol>[];
  for (final s in symbols) {
    if (isMeasureBarline(s.rhythm)) measure++;
    final signature = keySignature(s.rhythm);
    if (signature != null && measure >= from) read = signature;
    final wrong = read != null && read != key;
    final misled =
        wrong &&
        s.rhythm.startsWith('note') &&
        _midiRe.hasMatch(s.pitch) &&
        s.lift != 'N' &&
        !kept.contains(s.pitch) &&
        _lift[s.lift] == lift(read, s.pitch[0]) &&
        lift(read, s.pitch[0]) != lift(key, s.pitch[0]);
    out.add(
      !misled && !(wrong && signature != null)
          ? s
          : StaffSymbol(
              signature != null ? 'keySignature_$key' : s.rhythm,
              s.pitch,
              misled ? const {0: '_', 1: '#', -1: 'b'}[lift(key, s.pitch[0])]! : s.lift,
              s.position,
              s.slur,
              decoderSymbols: s.decoderSymbols,
              articulation: s.articulation,
            ),
    );
  }
  return out;
}

/// The pitches a staff's reading of its whole line leaves plain in measure [measure] or a neighbour: under its signature
/// such a note has a printed natural, or is outside the signature.
Set<String> plainPitches(List<StaffSymbol> line, int measure) {
  var at = 0;
  final out = <String>{};
  for (final s in line) {
    if (isMeasureBarline(s.rhythm)) at++;
    if ((at - measure).abs() <= 1 && s.rhythm.startsWith('note') && s.lift == '_') out.add(s.pitch);
  }
  return out;
}

/// Correct only weak sounding alterations. Carry is letter+octave within a bar; a key default
/// requires a strict system majority. Simultaneous strong accidentals protect other octaves.
List<StaffSymbol> consistentLifts(List<StaffSymbol> symbols, List<int?> majorityKeys) {
  const lifts = ['.', '_', '#', '##', 'N', 'b', 'bb'];
  const sounding = {0: '_', 1: '#', 2: '##', -1: 'b', -2: 'bb'};
  final out = [...symbols];
  var bar = 0;
  int? key;
  final carry = <String, int>{};
  var events = <int>[];
  var skipChord = false;

  void flush() {
    final groups = <List<int>>[];
    var chord = false;
    for (final i in events) {
      if (symbols[i].rhythm == 'chord') {
        chord = true;
      } else {
        if (chord && groups.isNotEmpty) {
          groups.last.add(i);
        } else {
          groups.add([i]);
        }
        chord = false;
      }
    }
    for (final group in groups) {
      int? expected(StaffSymbol s) {
        if (carry.containsKey(s.pitch)) return carry[s.pitch];
        final majority = bar < majorityKeys.length ? majorityKeys[bar] : null;
        if (key == null || key != majority) return null;
        final letter = s.pitch[0];
        if (key > 0 && 'FCGDAEB'.substring(0, key.clamp(0, 7)).contains(letter)) return 1;
        if (key < 0 && 'BEADGCF'.substring(0, (-key).clamp(0, 7)).contains(letter)) return -1;
        return 0;
      }

      double? margin(StaffSymbol s, int want) {
        final logits = s.liftLogits;
        final actual = lifts.indexOf(s.lift), target = lifts.indexOf(sounding[want]!);
        if (logits == null || logits.length != 7 || actual < 0) return null;
        return logits[actual] - logits[target];
      }

      for (final i in group) {
        final s = symbols[i];
        if (!s.rhythm.startsWith('note') || !_midiRe.hasMatch(s.pitch) || !_lift.containsKey(s.lift)) continue;
        final want = expected(s);
        if (want == null || _lift[s.lift] == want) continue;
        final m = margin(s, want);
        if (m == null || !m.isFinite || m >= 2.0) continue;
        final protected = group.any((j) {
          final peer = symbols[j];
          return j != i &&
              peer.rhythm.startsWith('note') &&
              peer.pitch.startsWith(s.pitch[0]) &&
              _lift[peer.lift] == _lift[s.lift] &&
              (margin(peer, want) ?? double.negativeInfinity) >= 2.0;
        });
        if (!protected) {
          out[i] = StaffSymbol(
            s.rhythm,
            s.pitch,
            sounding[want]!,
            s.position,
            s.slur,
            decoderSymbols: s.decoderSymbols,
            liftLogits: s.liftLogits,
            articulation: s.articulation,
          );
        }
      }
      for (final i in group) {
        final s = out[i];
        if (s.rhythm.startsWith('note') && _midiRe.hasMatch(s.pitch) && _lift.containsKey(s.lift))
          carry[s.pitch] = _lift[s.lift]!;
      }
    }
    events = [];
  }

  for (var i = 0; i < symbols.length; i++) {
    final r = symbols[i].rhythm;
    if (isMeasureBarline(r)) {
      flush();
      carry.clear();
      skipChord = false;
      bar++;
    } else if (r.startsWith('keySignature')) {
      flush();
      key = keySignature(r);
      carry.clear();
    } else if (r == 'chord') {
      if (skipChord) {
        skipChord = false;
      } else {
        events.add(i);
      }
    } else if (r.startsWith('note') || r.startsWith('rest')) {
      if (duration(r) == null) {
        if (events.isNotEmpty && symbols[events.last].rhythm == 'chord') events.removeLast();
        // A grace note consumes no ticks, but its accidental still carries to later notes.
        events.add(i);
        skipChord = true;
      } else {
        skipChord = false;
        events.add(i);
      }
    }
  }
  flush();
  return out;
}

List<int?> systemMajorityKeys(List<ParsedStaff> staffs) {
  final n = staffs.fold(0, (n, s) => s.measures.length > n ? s.measures.length : n);
  return [
    for (var i = 0; i < n; i++)
      () {
        final keys = [
          for (final s in staffs)
            if (i < s.measures.length) s.keyAt(i),
        ];
        final counts = <int, int>{};
        for (final key in keys) {
          if (key != null) counts.update(key, (n) => n + 1, ifAbsent: () => 1);
        }
        for (final e in counts.entries) {
          if (e.value * 2 > keys.length) return e.key;
        }
        return null;
      }(),
  ];
}

/// Per system of a song ([systems]: its staves as read) the signature to take instead of the one read; null where the
/// reading stands. A change of key is printed at the end of the system before, so a system whose staves disagree,
/// between two systems in the same key, is in that key too: six flats on a dirty copy read as four, five and six (주께
/// 영광 m051). Staves that disagree without any majority take what one of them and the next system read.
List<int?> carriedKeys(List<List<ParsedStaff>> systems) {
  final majority = [for (final staves in systems) systemMajorityKeys(staves)];
  final read = [
    for (final staves in systems)
      {
        for (final staff in staves)
          if (staff.measures.isNotEmpty) staff.keyAt(0),
      },
  ];
  final out = List<int?>.filled(systems.length, null);
  bool doubtful(int s, int key) =>
      majority[s].isNotEmpty &&
      majority[s].first != key &&
      read[s].length > 1 &&
      majority[s].nonNulls.toSet().length < 2;
  int? key;
  for (var s = 0; s < systems.length; s++) {
    var next = s;
    while (key != null && next < systems.length && doubtful(next, key)) {
      next++;
    }
    if (next > s && next < systems.length && majority[next].firstOrNull == key) {
      out.fillRange(s, next, key);
      s = next;
    } else if (majority[s].isNotEmpty && majority[s].first == null && s + 1 < systems.length) {
      final after = majority[s + 1].firstOrNull;
      if (after != null && read[s].contains(after)) out[s] = after;
    }
    key = majority[s].nonNulls.lastOrNull ?? out[s] ?? key;
  }
  return out;
}

/// Legacy homr slur/chord proposals; image evidence is applied after all proposals.
void proposeGroupTies(List<NoteOut> previous, List<NoteOut> group) {
  final stops = {
    for (final n in group)
      if (n.slur.contains('slurStop')) n.pitch,
  };
  for (final n in previous) {
    if (n.slur.contains('slurStart') && stops.contains(n.pitch)) n.tie = true;
  }
  // homr marks a chord's tie on one note only; the chord's other notes that repeat in the
  // next chord are tied too. A tie into a chord: homr may put the stop on another note of it.
  final pitches = {for (final n in group) n.pitch};
  // A slur between different pitches is a phrase mark, not a tie: one of its ends must have
  // a same-pitch partner on the other side.
  final before = {for (final n in previous) n.pitch};
  final started = previous.any((n) => n.slur.contains('slurStart'));
  final stopped = group.any((n) => n.slur.contains('slurStop'));
  final partnered =
      previous.any((n) => n.slur.contains('slurStart') && pitches.contains(n.pitch)) ||
      group.any((n) => n.slur.contains('slurStop') && before.contains(n.pitch));
  if (previous.any((n) => n.tie) || (started && stopped && partnered)) {
    for (final n in previous) {
      if (pitches.contains(n.pitch)) n.tie = true;
    }
  }
}
