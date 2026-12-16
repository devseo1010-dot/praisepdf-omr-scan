/// Python and numpy number semantics the port depends on bit for bit.
library;

/// Python 3 `round(x)`: ties to even.
int pyRound(double v) {
  if ((v - v.truncateToDouble()).abs() == 0.5) {
    final f = v.floorToDouble();
    return (f % 2 == 0 ? f : f + 1).toInt();
  }
  return v.roundToDouble().toInt();
}

/// Python 3.12 `sum()` over floats: Neumaier compensated summation.
double pySum(Iterable<double> values) {
  var s = 0.0, c = 0.0;
  var first = true;
  for (final x in values) {
    if (first) {
      s = x;
      first = false;
      continue;
    }
    final t = s + x;
    c += s.abs() >= x.abs() ? (s - t) + x : (x - t) + s;
    s = t;
  }
  return c != 0 && c.isFinite ? s + c : s;
}

/// `np.add.reduce` on a float64 array: numpy's pairwise summation, blocks of 128.
double npSum(List<double> a, [int start = 0, int? end]) {
  final n = (end ?? a.length) - start;
  if (n < 8) {
    var res = -0.0;
    for (var i = start; i < start + n; i++) {
      res += a[i];
    }
    return res;
  }
  if (n <= 128) {
    final r = a.sublist(start, start + 8);
    var i = 8;
    for (; i < n - (n % 8); i += 8) {
      for (var j = 0; j < 8; j++) {
        r[j] += a[start + i + j];
      }
    }
    var res = ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]));
    for (; i < n; i++) {
      res += a[start + i];
    }
    return res;
  }
  var n2 = n ~/ 2;
  n2 -= n2 % 8;
  return npSum(a, start, start + n2) + npSum(a, start + n2, start + n);
}

double npMean(List<double> a) => npSum(a) / a.length;

/// `np.median`.
double npMedian(Iterable<num> values) {
  final s = [for (final v in values) v.toDouble()]..sort();
  final n = s.length;
  return n.isOdd ? s[n ~/ 2] : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
}

/// Python slice bounds of `[start:stop]` over [length]: negative bounds count from the end, the
/// rest clamp. Returns an empty range as start >= stop.
(int, int) pySlice(int start, int stop, int length) {
  int norm(int v) => v < 0 ? (v + length < 0 ? 0 : v + length) : (v > length ? length : v);
  return (norm(start), norm(stop));
}
