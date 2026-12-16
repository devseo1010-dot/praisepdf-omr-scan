/// The few OpenCV operations raster.py's back half uses, on 0/1 masks. Answers are checked against
/// cv2 in test/back/cv_lite_test.dart.
library;

import 'dart:typed_data';

/// `cv2.morphologyEx(mask, MORPH_CLOSE, np.ones((k, 1)))`. OpenCV keeps the same anchor (k ~/ 2) for
/// the dilation and the erosion, and treats outside the image as 0 when dilating, 1 when eroding.
Uint8List closeVertical(Uint8List mask, int w, int h, int k) {
  final a = k ~/ 2;
  final dilated = Uint8List(w * h), out = Uint8List(w * h);
  final prefix = Int32List(h + 1);
  for (var x = 0; x < w; x++) {
    for (var y = 0; y < h; y++) {
      prefix[y + 1] = prefix[y] + mask[y * w + x];
    }
    for (var y = 0; y < h; y++) {
      final lo = y - a < 0 ? 0 : y - a, hi = y - a + k > h ? h : y - a + k;
      if (hi > lo && prefix[hi] - prefix[lo] > 0) dilated[y * w + x] = 1;
    }
    for (var y = 0; y < h; y++) {
      prefix[y + 1] = prefix[y] + dilated[y * w + x];
    }
    for (var y = 0; y < h; y++) {
      final lo = y - a < 0 ? 0 : y - a, hi = y - a + k > h ? h : y - a + k;
      if (hi <= lo || prefix[hi] - prefix[lo] == hi - lo) out[y * w + x] = 1;
    }
  }
  return out;
}

class Component {
  final int label;
  int x, y, right, bottom, area = 0;
  Component(this.label, this.x, this.y) : right = x, bottom = y;
  int get w => right - x + 1;
  int get h => bottom - y + 1;
}

/// 8-connected components of [mask]. Labels start at 1 in raster order of the first pixel; every
/// caller only asks whether any component qualifies, so cv2's own numbering does not matter.
({Int32List labels, List<Component> components}) connectedComponents(Uint8List mask, int w, int h) {
  final labels = Int32List(w * h);
  final components = <Component>[];
  final stack = <int>[];
  for (var i = 0; i < mask.length; i++) {
    if (mask[i] == 0 || labels[i] != 0) continue;
    final c = Component(components.length + 1, i % w, i ~/ w);
    components.add(c);
    labels[i] = c.label;
    stack.add(i);
    while (stack.isNotEmpty) {
      final p = stack.removeLast();
      final px = p % w, py = p ~/ w;
      c.area++;
      if (px < c.x) c.x = px;
      if (px > c.right) c.right = px;
      if (py < c.y) c.y = py;
      if (py > c.bottom) c.bottom = py;
      for (var dy = -1; dy <= 1; dy++) {
        final ny = py + dy;
        if (ny < 0 || ny >= h) continue;
        for (var dx = -1; dx <= 1; dx++) {
          final nx = px + dx;
          if (nx < 0 || nx >= w) continue;
          final q = ny * w + nx;
          if (mask[q] != 0 && labels[q] == 0) {
            labels[q] = c.label;
            stack.add(q);
          }
        }
      }
    }
  }
  return (labels: labels, components: components);
}

/// A hole contour from `cv2.findContours(comp, RETR_CCOMP, ...)`: `boundingRect` x, y and `contourArea`.
class Hole {
  final int x, y;
  final double area;
  const Hole(this.x, this.y, this.area);
}

const _dx = [1, 1, 0, -1, -1, -1, 0, 1], _dy = [0, -1, -1, -1, 0, 1, 1, 1];

/// The holes of one 8-connected component, by OpenCV's border following (Suzuki 85, the marks of
/// `icvFetchContour`): a hole's contour runs through the foreground pixels around it.
List<Hole> holesOf(Uint8List comp, int w, int h) {
  final width = w + 2, height = h + 2;
  final img = Int32List(width * height);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      img[(y + 1) * width + x + 1] = comp[y * w + x];
    }
  }
  final deltas = [for (var i = 0; i < 16; i++) _dx[i & 7] + _dy[i & 7] * width];
  final holes = <Hole>[];
  var nbd = 1;

  void follow(int origin, bool isHole) {
    nbd++;
    var s = isHole ? 0 : 4;
    var sEnd = s;
    int i1;
    do {
      s = (s - 1) & 7;
      i1 = origin + deltas[s];
    } while (img[i1] == 0 && s != sEnd);
    if (s == sEnd) {
      img[origin] = -nbd;
      return;
    }
    var i3 = origin;
    var px = origin % width, py = origin ~/ width;
    var minX = px, minY = py;
    final xs = <int>[], ys = <int>[];
    while (true) {
      sEnd = s;
      var i4 = i3;
      while (s < 15) {
        i4 = i3 + deltas[++s];
        if (img[i4] != 0) break;
      }
      s &= 7;
      if (s >= 1 && s - 1 < sEnd) {
        img[i3] = -nbd;
      } else if (img[i3] == 1) {
        img[i3] = nbd;
      }
      xs.add(px);
      ys.add(py);
      if (px < minX) minX = px;
      if (py < minY) minY = py;
      px += _dx[s];
      py += _dy[s];
      if (i4 == origin && i3 == i1) break;
      i3 = i4;
      s = (s + 4) & 7;
    }
    if (!isHole) return;
    var a = 0;
    for (var i = 0; i < xs.length; i++) {
      final j = i + 1 == xs.length ? 0 : i + 1;
      a += xs[i] * ys[j] - ys[i] * xs[j];
    }
    holes.add(Hole(minX - 1, minY - 1, a.abs() / 2));
  }

  for (var y = 1; y < height - 1; y++) {
    final row = y * width;
    var prev = 0, x = 1;
    while (x < width - 1) {
      final p = img[row + x];
      if (p == prev) {
        x++;
        continue;
      }
      final outer = prev == 0 && p == 1;
      final hole = !outer && p == 0 && prev >= 1;
      if (outer || hole) {
        follow(row + x - (hole ? 1 : 0), hole);
        prev = img[row + x];
      } else {
        prev = p;
      }
      x++;
    }
  }
  return holes;
}
