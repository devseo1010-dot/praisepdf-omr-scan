/// Accidentals weighed across the staves of a system.
library;

import 'dart:math' as math;

import '../types.dart';
import 'notation.dart';

const _lifts = ['_', '#', 'b'];
const _logitAt = {'_': 1, '#': 2, 'b': 5};

/// What one staff's reading weighs at most on another's, in logits, and the share of it that counts. A clear reading
/// (about 10) stands against one other staff, as a true cross relation does, and gives way to two.
const _cap = 8.0, _share = 0.7;

/// [staves], the symbols of one system's staves, with each note's reading of its accidental backed or opposed by the
/// other notes of the same letter struck at the same moment: the choir's D over the piano's D flat is a flat missed,
/// not harmony (넉넉히 m094). A note whose own reading is outweighed takes the others' accidental, and every note's
/// logits carry that weight, for [consistentLifts] to go by. Staves whose measure does not add up to what most
/// staves have take no part in that measure.
List<List<StaffSymbol>> agreeingLifts(List<List<StaffSymbol>> staves) {
  final bars = [for (final symbols in staves) _onsets(symbols)];
  final out = [
    for (final symbols in staves) [...symbols],
  ];
  final count = _most([for (final b in bars) b.length]);
  for (var bar = 0; bar < count; bar++) {
    final present = [
      for (var k = 0; k < staves.length; k++)
        if (bars[k].length == count) k,
    ];
    final length = _most([for (final k in present) bars[k][bar].length]);
    final struck = <(int, String), List<(int, int)>>{};
    for (final k in present) {
      if (bars[k][bar].length != length) continue;
      for (final (tick, i) in bars[k][bar].notes) {
        struck.putIfAbsent((tick, staves[k][i].pitch[0]), () => []).add((k, i));
      }
    }
    for (final notes in struck.values) {
      if (notes.length < 2) continue;
      for (final (k, i) in notes) {
        final s = staves[k][i];
        final own = s.liftLogits!;
        final weighed = [...own];
        for (final lift in _lifts) {
          if (lift == s.lift) continue;
          final at = _logitAt[lift]!;
          for (final (ok, oi) in notes) {
            if (ok == k && oi == i) continue;
            final other = staves[ok][oi].liftLogits!;
            weighed[at] += _share * (other[at] - other[_logitAt[s.lift]!]).clamp(-_cap, _cap);
          }
        }
        final best = _lifts.reduce((a, b) => weighed[_logitAt[b]!] > weighed[_logitAt[a]!] ? b : a);
        // Only an accidental another staff shows is taken over.
        final lift = notes.any((n) => staves[n.$1][n.$2].lift == best) ? best : s.lift;
        out[k][i] = StaffSymbol(
          s.rhythm,
          s.pitch,
          lift,
          s.position,
          s.slur,
          decoderSymbols: s.decoderSymbols,
          // A reading that stands keeps its own weight against the others: a printed cross relation is as sure as it was
          // (주의 손에 m083: D sharp under two voices' D).
          liftLogits: lift == s.lift ? [for (var l = 0; l < own.length; l++) math.min(own[l], weighed[l])] : weighed,
          articulation: s.articulation,
        );
      }
    }
  }
  return out;
}

int _most(List<int> values) {
  final counts = <int, int>{};
  for (final v in values) {
    counts.update(v, (n) => n + 1, ifAbsent: () => 1);
  }
  return counts.entries.fold((
    0,
    0,
  ), (a, e) => e.value > a.$2 || e.value == a.$2 && e.key > a.$1 ? (e.key, e.value) : a).$1;
}

typedef _Bar = ({int length, List<(int, int)> notes});

/// Per measure its length and the tick and index of every note whose accidental can be weighed.
List<_Bar> _onsets(List<StaffSymbol> symbols) {
  final out = <_Bar>[];
  var notes = <(int, int)>[];
  var start = 0, end = 0;
  var chord = false, skipChord = false, any = false;
  void close() {
    out.add((length: end, notes: notes));
    notes = [];
    start = end = 0;
    chord = skipChord = any = false;
  }

  for (final (i, s) in symbols.indexed) {
    final r = s.rhythm;
    if (isMeasureBarline(r)) {
      close();
    } else if (r == 'chord') {
      chord = !skipChord;
      skipChord = false;
    } else if (r.startsWith('note') || r.startsWith('rest')) {
      final d = duration(r);
      if (d == null) {
        skipChord = true; // a grace note takes no time
        continue;
      }
      if (chord && any) {
        end = math.min(end, start + d);
      } else {
        start = end;
        end = start + d;
      }
      any = true;
      chord = skipChord = false;
      if (r.startsWith('note') &&
          _logitAt.containsKey(s.lift) &&
          (s.liftLogits?.length ?? 0) == 7 &&
          s.pitch.length > 1) {
        notes.add((start, i));
      }
    }
  }
  if (any) close();
  return out;
}
