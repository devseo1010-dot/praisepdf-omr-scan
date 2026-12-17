/// Which global part each system's staff belongs to, across a whole score.
library;

import 'package:omr_core/scan_song.dart' show instrumentLabel;
import 'package:omr_core/staff_labels.dart';

import 'labels.dart';
import 'notation.dart';
import 'py_num.dart';

(String, int, int) clefAttrs(String? clef) {
  if (clef != null && clef.replaceAll('_', '-').startsWith('clef-F')) return ('F', 4, 0);
  if (clef != null && clef.replaceAll('_', '-').startsWith('clef-C')) return ('C', int.parse(clef[clef.length - 1]), 0);
  return ('G', 2, 0);
}

final _plainTreble = RegExp(r'^clef[-_]G2$');

class Descriptor {
  String name;
  String? role;
  bool piano;
  final bool plainTreble;
  final (String, int, int) clef;
  final double? pitch;

  /// Whether the staff stands under the choir's bracket; null when the system shows none.
  final bool? inChoir;
  Descriptor(this.name, this.role, this.piano, this.clef, this.plainTreble, this.pitch, {this.inChoir});
  Descriptor copy() => Descriptor(name, role, piano, clef, plainTreble, pitch, inChoir: inChoir);
}

/// [openingClef]: the staff's clef is the one it opens with ([ParsedStaff.staffClef]), not raster.py's last.
Descriptor staffDescriptor(
  ParsedStaff parsed,
  StaffLabel label,
  bool piano, {
  bool openingClef = false,
  bool? inChoir,
}) {
  final clef = openingClef ? parsed.staffClef : parsed.clef;
  final pitches = [
    for (final m in parsed.measures)
      for (final e in m)
        if (!e.isChord && e.pitch != null) e.pitch!,
  ];
  return Descriptor(
    label.text,
    label.role,
    (piano && (label.role == null || label.role == 'PIANO')) || label.role == 'PIANO',
    clefAttrs(clef),
    clef == null || _plainTreble.hasMatch(clef),
    pitches.isEmpty ? null : npMedian(pitches),
    inChoir: inChoir,
  );
}

bool _sameNumbers(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Monotone alignment permits hidden reference staves and genuinely new labeled parts.
///
/// [namedEverywhere] holds the label identities ([labelIdentity]) the score prints on every
/// system where that part appears: an unlabeled staff is not one of those parts. The penalty
/// outweighs any range difference between staves of one clef, but not a clef difference: a staff
/// whose label OCR missed still finds its own part when no other part has its clef.
List<int?> matchParts(List<Descriptor> staves, List<Descriptor> parts, {Set<String> namedEverywhere = const {}}) {
  double cost(int i, int j) {
    final a = staves[i], b = parts[j];
    if (a.piano != b.piano) return double.infinity;
    final elsewhere = a.name.isEmpty && b.name.isNotEmpty && namedEverywhere.contains(labelIdentity(b.name))
        ? 2.5
        : 0.0;
    if (a.role != null && b.role != null && a.role != b.role) return double.infinity;
    if (a.name.isNotEmpty && b.name.isNotEmpty) {
      if (labelKey(a.name) == labelKey(b.name)) return -20;
      // Numbered divisi staves of the same role remain distinct.
      final an = labelNumbers(a.name), bn = labelNumbers(b.name);
      if (an.isNotEmpty && bn.isNotEmpty && !_sameNumbers(an, bn)) return double.infinity;
    }
    var value = (a.role != null && a.role == b.role ? -10.0 : 0.0) + elsewhere;
    value += a.clef != b.clef ? 3 : 0;
    // A line above the choir's bracket (a solo, the congregation) is none of the choir's staves, even where a choir
    // staff takes another clef for a while (주의 동산으로 m029: the men in the treble clef).
    if (!a.piano && a.inChoir != null && b.inChoir != null && a.inChoir != b.inChoir) value += 5;
    if (a.pitch != null && b.pitch != null) {
      final d = (a.pitch! - b.pitch!).abs() / 12;
      value += d < 2 ? d : 2;
    }
    // Align unlabeled piano staves from the bottom, even if a hand is hidden.
    if (a.piano) {
      final sa = staves.skip(i + 1).where((s) => s.piano).length, sb = parts.skip(j + 1).where((p) => p.piano).length;
      value += (sa - sb).abs();
    }
    return value;
  }

  final memo = <int, (double, List<int?>)>{};
  (double, List<int?>) align(int i, int j) {
    if (i == staves.length) return (0.0, const []);
    if (j == parts.length) return (8.0 * (staves.length - i), List<int?>.filled(staves.length - i, null));
    return memo[i * (parts.length + 1) + j] ??= () {
      final (t0, m0) = align(i + 1, j + 1);
      var best = cost(i, j) + t0;
      List<int?> mapping = [j, ...m0];
      final (t1, m1) = align(i, j + 1);
      if (t1 < best) {
        best = t1;
        mapping = m1;
      }
      final (t2, m2) = align(i + 1, j);
      if (8 + t2 < best) {
        best = 8 + t2;
        mapping = [null, ...m2];
      }
      return (best, mapping);
    }();
  }

  return align(0, 0).$2;
}

class SystemRecord {
  final List<Descriptor> descriptors;
  final List<MeasureRecord> measures = [];
  List<int> mapping = const [];

  /// Whether Hangul words were read in the system; null when the page's text is unknown.
  final bool? worded;

  /// Whether the words under its braced staves showed them sung (see `sungPairs`): no other system's brace
  /// spreads to it.
  final bool sung;
  SystemRecord(this.descriptors, {this.worded, this.sung = false});
}

/// One written measure while the score is being built; `staff` of its notes is local until the
/// global parts are known.
class MeasureRecord {
  final int page, system, index;
  final List<double> box, pageSize;
  List<int> staves;
  Map<int, (String, int, int, int)> attributes;
  List<bool> piano;
  final int length;
  bool startRepeat = false, endRepeat = false;
  final List<NoteOut> notes;
  final Map<int, List<List<NoteOut>>> groups;
  final List<int> staffMeasureCounts;
  final int bars;
  final Map<int, int> staffTotals;
  List<List<double>>? staffSpans;

  /// Not saved: x of each notehead column in this measure per local staff, left to right, in
  /// page display units. Lyrics use them to place syllables under the notes that were seen.
  Map<int, List<double>> headColumns = const {};

  /// Writes each note's printed letter (raster.py had none, so its parity runs leave it out).
  bool letters = false;

  /// Syllables under this measure: [global staff, onset tick, verse (1 = top line), text].
  final lyrics = <List<Object>>[];

  /// Syllables read under this measure that no note took (its notes were not recognized):
  /// [global staff, verse, text, x as a fraction of the measure's width]. A note the officer adds
  /// in review takes them (omr_core's reattachWaitingLyrics).
  final waitingLyrics = <List<Object>>[];

  /// Syllables in [lyrics] that were probably misread, for review to mark:
  /// [global staff, onset tick, verse, why].
  final lyricDoubts = <List<Object>>[];
  MeasureRecord(
    this.page,
    this.system,
    this.index,
    this.box,
    this.pageSize,
    this.staves,
    this.attributes,
    this.piano,
    this.length,
    this.notes,
    this.groups,
    this.staffMeasureCounts,
    this.bars,
    this.staffTotals,
  );

  Map<String, dynamic> toJson() => {
    'startRepeat': startRepeat,
    'endRepeat': endRepeat,
    'page': page,
    'system': system,
    'index': index,
    'box': box,
    'pageSize': pageSize,
    'staves': staves,
    'attributes': {
      for (final e in attributes.entries) '${e.key}': [e.value.$1, e.value.$2, e.value.$3, e.value.$4],
    },
    'piano': piano,
    'length': length,
    'notes': [
      for (final n in notes)
        {
          'voice': 1,
          'pitch': n.pitch,
          'start': n.start,
          'duration': n.duration,
          'staff': n.staff,
          if (n.tie) 'tie': true,
          if (n.staccato) 'staccato': true,
          if (letters && n.writtenStep != null) 'letter': n.writtenStep! % 7,
        },
    ],
    if (staffSpans != null) 'staffSpans': staffSpans,
    if (lyrics.isNotEmpty) 'lyrics': lyrics,
    if (waitingLyrics.isNotEmpty) 'waitingLyrics': waitingLyrics,
    if (lyricDoubts.isNotEmpty) 'lyricDoubts': lyricDoubts,
    'staffMeasureCounts': staffMeasureCounts,
    'bars': bars,
    'staffTotals': {for (final e in staffTotals.entries) '${e.key}': e.value},
  };
}

/// A brace is drawn the same on every system of a song, but its detection can miss on a page whose
/// staff ends were found a little off: when two or more systems with the same staves (count and
/// clefs) show a brace joining the same two staves and no others, the others with those staves get
/// it too. A run of three or more piano flags is a misread flag, not a brace, and spreads nothing.
/// Labeled staves keep what their label says. A wordless system of just those two staves is the
/// piano alone.
void _spreadBraces(List<SystemRecord> systems) {
  String shape(SystemRecord s) => s.descriptors.map((d) => d.clef.$1).join();
  final groups = <String, List<SystemRecord>>{};
  final piano = <(String, String)>{};
  for (final s in systems) {
    (groups[shape(s)] ??= []).add(s);
  }
  bool braced(SystemRecord s, int i) {
    final d = s.descriptors;
    return d[i].piano && d[i + 1].piano && (i == 0 || !d[i - 1].piano) && (i + 2 == d.length || !d[i + 2].piano);
  }

  (String, String) hands(SystemRecord s, int i) => (s.descriptors[i].clef.$1, s.descriptors[i + 1].clef.$1);

  // How often the song shows its piano at the foot of a system: there, one brace in a system of a rarer shape is enough
  // (주께 영광 p8, whose braces the copy cut off).
  final foot = <(String, String), int>{};
  for (final s in systems) {
    final n = s.descriptors.length;
    if (n > 2 && braced(s, n - 2)) foot.update(hands(s, n - 2), (c) => c + 1, ifAbsent: () => 1);
  }
  for (final group in groups.values) {
    final n = group.first.descriptors.length;
    for (var i = 0; i + 1 < n; i++) {
      final pair = hands(group.first, i);
      final seen = group.where((s) => braced(s, i)).length;
      if (seen < 2 && !(seen == 1 && n > 2 && i == n - 2 && foot[pair]! > 2)) continue;
      piano.add(pair);
      for (final s in group) {
        if (s.sung || s.descriptors[i].piano || s.descriptors[i + 1].piano) continue;
        if (s.descriptors[i].role != null || s.descriptors[i + 1].role != null) continue;
        // A system with words has the one piano: a brace seen over two other staves here, and on none of the other
        // systems, is the choir's bracket with a copier's specks beside it (주님 기뻐하시리 m029).
        for (var j = 0; s.worded == true && j + 1 < n; j++) {
          if ((j - i).abs() < 2 || !braced(s, j) || group.where((x) => braced(x, j)).length > 1) continue;
          _setPiano(s, [j, j + 1], piano: false);
        }
        _setPiano(s, [i, i + 1]);
      }
    }
  }
  // A system of just the piano's two staves with no words under it, in a song whose piano those
  // staves match, is the piano alone (an introduction or interlude) even where its brace was
  // missed: a choir sings words.
  for (final s in systems) {
    final d = s.descriptors;
    if (s.worded != false || d.length != 2 || d.any((x) => x.piano || x.role != null)) continue;
    if (piano.contains((d[0].clef.$1, d[1].clef.$1))) _setPiano(s, [0, 1]);
  }
}

/// Voices go down the system from treble to bass, so in a song with a piano a system that shows no
/// piano and ends in an unlabeled treble staff below a sung bass staff has lost the piano's left
/// hand to the reading: that last staff is its right hand. (A double choir's second treble staff has
/// its bass staff under it.)
void _trebleBelowBass(List<SystemRecord> systems) {
  if (!systems.any((s) => s.descriptors.any((d) => d.piano))) return;
  for (final s in systems) {
    final d = s.descriptors;
    if (d.length < 2 || d.any((x) => x.piano) || d.last.role != null || d.last.clef.$1 != 'G') continue;
    if (d.take(d.length - 1).any((x) => x.clef.$1 == 'F')) _setPiano(s, [d.length - 1]);
  }
}

void _setPiano(SystemRecord s, List<int> staves, {bool piano = true}) {
  for (final k in staves) {
    s.descriptors[k].piano = piano;
    for (final measure in s.measures) {
      measure.piano = [...measure.piano]..[k] = piano;
    }
  }
}

/// The score's parts; sets each system's [SystemRecord.mapping].
List<Descriptor> globalParts(List<SystemRecord> systems, {bool harmonizePiano = true, bool evidenceFirst = false}) {
  if (systems.isEmpty) return [];
  if (harmonizePiano) _spreadBraces(systems);
  // Count original layouts before correcting isolated unlabeled flag differences.
  final layouts = [for (final s in systems) s.descriptors.map((d) => d.piano ? '1' : '0').join()];
  final counts = <int, Map<String, int>>{};
  for (final layout in layouts) {
    (counts[layout.length] ??= {}).update(layout, (n) => n + 1, ifAbsent: () => 1);
  }
  for (var si = 0; harmonizePiano && si < systems.length; si++) {
    final system = systems[si], layout = layouts[si];
    final frequencies = counts[layout.length]!;
    final common = frequencies.entries.reduce((a, b) => b.value > a.value ? b : a);
    if (common.value < 2 || common.value <= frequencies[layout]!) continue;
    final differences = [
      for (var i = 0; i < layout.length; i++)
        if (layout[i] != common.key[i]) i,
    ];
    // One flag off, or a whole brace missed: two adjacent staves the other systems of this size
    // print as a piano (a brace the page drew too faint to find).
    // Only staves with no words shown sung, sounding where the piano sounds on the other systems: a
    // choir pair printed alone, or a system that lost a staff, only looks like a missed brace.
    final like = systems[layouts.indexOf(common.key)];
    final missedBrace =
        differences.length == 2 &&
        differences[1] == differences[0] + 1 &&
        differences.every((k) => common.key[k] == '1') &&
        !system.sung &&
        differences.every((k) {
          final mine = system.descriptors[k].pitch, theirs = like.descriptors[k].pitch;
          return mine == null || theirs == null || (mine - theirs).abs() <= 7;
        });
    if (differences.length != 1 && !missedBrace) continue;
    // A printed role stays, except that a staff printed Piano may join the piano it was missed from.
    if (differences.any(
      (k) => system.descriptors[k].role != null && (system.descriptors[k].role != 'PIANO' || common.key[k] != '1'),
    )) {
      continue;
    }
    for (final staff in differences) {
      final piano = common.key[staff] == '1';
      system.descriptors[staff].piano = piano;
      for (final measure in system.measures) {
        measure.piano = [...measure.piano]..[staff] = piano;
      }
    }
  }
  if (harmonizePiano) _trebleBelowBass(systems);
  var reference = systems.first;
  for (final s in systems) {
    if (s.descriptors.length > reference.descriptors.length) reference = s;
  }
  final parts = [for (final d in reference.descriptors) d.copy()];
  // Prefer labeled evidence before mapping systems that can only inherit identities.
  int labeledCount(SystemRecord s) => s.descriptors.where((d) => d.role != null).length;
  final ordered = [for (var i = 0; i < systems.length; i++) i]
    ..sort(
      (a, b) => labeledCount(systems[a]) != labeledCount(systems[b])
          ? labeledCount(systems[b]) - labeledCount(systems[a])
          : a - b,
    );
  for (final si in ordered) {
    final descriptors = systems[si].descriptors;
    final mapping = matchParts(descriptors, parts);
    var offset = 0;
    for (var i = 0; i < mapping.length; i++) {
      final target = mapping[i];
      if (target == null) {
        final following = mapping.skip(i + 1).firstWhere((j) => j != null, orElse: () => parts.length - offset)!;
        parts.insert(following + offset, descriptors[i].copy());
        offset++;
      } else {
        final part = parts[target + offset];
        // A printed name wins over none, and over the converter's own guess that it is an instrument.
        if ((part.name.isEmpty || part.name == instrumentLabel) &&
            descriptors[i].name.isNotEmpty &&
            descriptors[i].name != instrumentLabel) {
          part
            ..name = descriptors[i].name
            ..role = descriptors[i].role;
        }
      }
    }
  }
  // A system without sung-staff labels keeps the order of the latest earlier system with the same
  // staff layout: choirs label once and carry the order on, and ranges alone can swap parts.
  // With [evidenceFirst], the order an unlabeled layout starts with comes from the ranges of all
  // its systems together: an opening where the choir rests under a piano introduction says nothing
  // about which part a staff is, and one system's range can lean either way.
  final lastByLayout = <String, List<int?>>{};
  // With [evidenceFirst] a sung staff's clef is part of its layout: a lone bass staff (the men
  // alone) does not take the order of a lone treble staff (the women, or a solo).
  String layoutOf(SystemRecord s) =>
      s.descriptors.map((x) => x.piano ? '1' : (evidenceFirst ? '0${x.clef.$1}${x.clef.$3}' : '0')).join(',');
  final pooled = <String, List<int?>>{};
  if (evidenceFirst) {
    final bySystems = <String, List<SystemRecord>>{};
    for (final system in systems) {
      (bySystems[layoutOf(system)] ??= []).add(system);
    }
    final together = {
      for (final MapEntry(key: layout, value: group) in bySystems.entries)
        layout: [
          for (var k = 0; k < group.first.descriptors.length; k++)
            () {
              final pitches = [
                for (final s in group)
                  if (s.descriptors[k].pitch != null) s.descriptors[k].pitch!,
              ];
              final d = group.first.descriptors[k];
              return Descriptor(
                d.name,
                d.role,
                d.piano,
                d.clef,
                d.plainTreble,
                pitches.isEmpty ? null : npMedian(pitches),
                inChoir: d.inChoir,
              );
            }(),
        ],
    };
    // The parts' ranges too come from every system that shows them all, not the first alone.
    final reference = [for (final p in parts) p.copy()];
    together.forEach((layout, staves) {
      if (staves.length != parts.length) return;
      final mapping = matchParts(staves, parts);
      for (var k = 0; k < staves.length; k++) {
        final j = mapping[k];
        final p = parts[j ?? 0];
        if (j != null)
          reference[j] = Descriptor(
            p.name,
            p.role,
            p.piano,
            p.clef,
            p.plainTreble,
            staves[k].pitch ?? p.pitch,
            inChoir: p.inChoir,
          );
      }
    });
    together.forEach((layout, staves) => pooled[layout] = matchParts(staves, reference));
  }
  // A label read on two systems in a row is printed wherever its part appears (short names on
  // every system), so a staff without it is another part: the women's staff after a solo ends is
  // the top treble staff like the solo's, and neither its order nor its range tells them apart. A
  // label printed only where the layout changes (first system, a new staff) says nothing there.
  final namedEverywhere = <String>{};
  Set<String> named(SystemRecord s) => {
    for (final x in s.descriptors)
      if (!x.piano && x.name.isNotEmpty) labelIdentity(x.name),
  };
  // raster.py (the parity mode, without [evidenceFirst]) does not read it.
  for (var i = 0; evidenceFirst && i + 1 < systems.length; i++) {
    namedEverywhere.addAll(named(systems[i]).intersection(named(systems[i + 1])));
  }
  bool takesAnotherName(List<Descriptor> d, List<int?> mapping) => [
    for (var i = 0; i < d.length; i++)
      if (d[i].name.isEmpty && mapping[i] != null && namedEverywhere.contains(labelIdentity(parts[mapping[i]!].name)))
        i,
  ].isNotEmpty;
  for (final system in systems) {
    final d = system.descriptors;
    final layout = layoutOf(system);
    final labeled = d.any((x) => !x.piano && x.name.isNotEmpty);
    // An unlabeled system takes an earlier order only if that order gives none of its staves a
    // name it would have printed.
    List<int?>? inherited = !labeled ? (lastByLayout[layout] ?? pooled[layout]) : null;
    if (inherited != null && takesAnotherName(d, inherited)) inherited = null;
    final mapping = inherited ?? matchParts(d, parts, namedEverywhere: namedEverywhere);
    if (labeled || !lastByLayout.containsKey(layout)) lastByLayout[layout] = mapping;
    if (mapping.any((m) => m == null)) throw StateError('could not map all system staves to global parts');
    system.mapping = mapping.cast<int>().toList();
  }
  for (final p in parts) {
    // Named as well, so that it does not count among the choir's unnamed staves.
    if (p.piano || p.inChoir != false || p.name.isNotEmpty || p.role != null) continue;
    p.name = '솔로';
    p.role = 'SOLO';
  }
  return parts;
}

/// A line of text read on a page, in PDF points: [left], [top] and [bottom] of its box.
typedef PageText = ({int page, String text, double left, double top, double bottom});

/// Section marks ("man solo", "Choir", [sectionRole]) printed just above a sung staff at a
/// measure's start hand that staff to a solo, or back to the choir, from that measure on: a solo
/// sung on the women's staff is not the women's part. A solo mark gives the staff's part a solo
/// part, added to [parts] just before it; the solo sings that staff until a choir mark above it or
/// a system that labels it. Returns each measure's staff → part mapping ([SystemRecord.mapping]
/// where no mark applies).
Map<MeasureRecord, List<int>> sectionMappings(
  List<SystemRecord> systems,
  List<Descriptor> parts,
  List<PageText> texts,
) {
  // (system, measure, local staff) → role of the mark there.
  final marks = <(int, int, int), String>{};
  for (final t in texts) {
    final role = sectionRole(t.text);
    if (role == null) continue;
    for (var si = 0; si < systems.length; si++) {
      final s = systems[si];
      for (var mi = 0; mi < s.measures.length; mi++) {
        final m = s.measures[mi], spans = m.staffSpans;
        if (m.page != t.page || spans == null) continue;
        for (var k = 0; k < spans.length; k++) {
          final top = spans[k][0], space = (spans[k][1] - spans[k][0]) / 4;
          final x0 = m.box[0], width = m.box[2] - m.box[0];
          // Above this staff and clear of the one over it, starting in the measure's first part.
          final above =
              t.bottom <= top + .5 * space && t.bottom >= top - 3 * space && (k == 0 || t.top > spans[k - 1][1]);
          if (!above || t.left < x0 - space || t.left >= x0 + .4 * width || s.descriptors[k].piano) continue;
          marks[(si, mi, k)] = role;
        }
      }
    }
  }
  final mappings = <MeasureRecord, List<int>>{};
  if (marks.isEmpty) return mappings;
  final soloOf = <int, int>{}; // choir part → its solo part, numbered past [parts] until placed
  final active = <int, int>{}; // choir part → solo part singing its staff now
  final added = <Descriptor>[];
  for (var si = 0; si < systems.length; si++) {
    final s = systems[si];
    for (var k = 0; k < s.mapping.length; k++) {
      final d = s.descriptors[k];
      if (d.name.isNotEmpty && d.role != 'SOLO') active.remove(s.mapping[k]);
    }
    for (var mi = 0; mi < s.measures.length; mi++) {
      for (var k = 0; k < s.mapping.length; k++) {
        final g = s.mapping[k];
        switch (marks[(si, mi, k)]) {
          case 'SOLO' when parts[g].role == 'SOLO':
            break; // the staff is the soloist's already
          case 'SOLO':
            active[g] = soloOf[g] ??= () {
              final d = s.descriptors[k];
              added.add(Descriptor('솔로', 'SOLO', false, d.clef, d.plainTreble, d.pitch));
              return parts.length + added.length - 1;
            }();
          case 'CHOIR':
            active.remove(g);
        }
      }
      mappings[s.measures[mi]] = [for (final g in s.mapping) active[g] ?? g];
    }
  }
  // Each solo part sits just before the part whose staff it sings.
  final order = <int>[
    for (var g = 0; g < parts.length; g++) ...[if (soloOf[g] case final solo?) solo, g],
  ];
  final place = {for (var i = 0; i < order.length; i++) order[i]: i};
  final all = [...parts, ...added];
  parts
    ..clear()
    ..addAll([for (final g in order) all[g]]);
  for (final s in systems) {
    s.mapping = [for (final g in s.mapping) place[g]!];
  }
  return {
    for (final e in mappings.entries) e.key: [for (final g in e.value) place[g]!],
  };
}
