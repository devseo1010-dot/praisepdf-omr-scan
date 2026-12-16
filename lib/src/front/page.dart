/// Page preprocessing before and after the segmentation model: raster.py's clean_page, homr's
/// autocrop, resize, CLAHE, patch splitting and merging, and the noise filter.
library;

import 'dart:typed_data';

import '../types.dart';
import 'cv.dart';

/// raster.py's `clean_page`: colored ink out, gaps it left in dark print bridged. RGB in, BGR out.
Uint8List cleanPage(Uint8List rgb, int w, int h) => cleanPageInPlace(Uint8List.fromList(rgb), w, h);

const _colored = 1, _dark = 2, _fill = 4;

/// [cleanPage] writing the BGR result over [rgb], so a full-resolution page needs one buffer, not two.
Uint8List cleanPageInPlace(Uint8List rgb, int w, int h) {
  final n = w * h;
  final flags = Uint8List(n);
  final out = rgb;
  final rowAny = Uint8List(h), colAny = Uint8List(w);
  for (var i = 0, p = 0; i < n; i++, p += 3) {
    final r = rgb[p], g = rgb[p + 1], b = rgb[p + 2];
    final mx = r > g ? (r > b ? r : b) : (g > b ? g : b);
    final mn = r < g ? (r < b ? r : b) : (g < b ? g : b);
    final c = mx > 70 && hsvSaturation(r, g, b) > 90;
    if (c) {
      flags[i] = _colored;
      rowAny[i ~/ w] = 1;
      colAny[i % w] = 1;
      out[p] = out[p + 1] = out[p + 2] = 255;
    } else {
      out[p] = b;
      out[p + 2] = r;
      if (mn < 110) flags[i] = _dark;
    }
  }
  // Runs along one axis; [line] and [pos] step through it.
  void bridge(int lines, int len, int lineStep, int posStep, Uint8List any, int? limit) {
    for (var l = 0; l < lines; l++) {
      if (any[l] == 0) continue;
      final base = l * lineStep;
      var a = 0;
      while (a < len) {
        if (flags[base + a * posStep] & _colored == 0) {
          a++;
          continue;
        }
        var b = a;
        while (b < len && flags[base + b * posStep] & _colored != 0) {
          b++;
        }
        if ((limit == null || b - a <= limit) && a >= 2 && b + 2 <= len) {
          final before = flags[base + (a - 2) * posStep] & _dark != 0 || flags[base + (a - 1) * posStep] & _dark != 0;
          final after = flags[base + b * posStep] & _dark != 0 || flags[base + (b + 1) * posStep] & _dark != 0;
          if (before && after) {
            for (var q = a; q < b; q++) {
              flags[base + q * posStep] |= _fill;
            }
          }
        }
        a = b;
      }
    }
  }

  bridge(h, w, w, 1, rowAny, null);
  bridge(w, h, 1, w, colAny, 45);
  for (var i = 0, p = 0; i < n; i++, p += 3) {
    if (flags[i] & _fill != 0) out[p] = out[p + 1] = out[p + 2] = 0;
  }
  return out;
}

/// homr's `autocrop` on a BGR page: (x, y, w, h) to keep, or null for the whole page.
List<int>? autocropRect(Uint8List bgr, int w, int h) {
  final hist = histogram(bgr, stride: 3);
  var dominant = 0;
  for (var i = 1; i < 256; i++) {
    if (hist[i] > hist[dominant]) dominant = i;
  }
  // Gray, thresholded and closed in two page-sized buffers.
  final morph = bgrToGray(bgr, w, h);
  final px = morph.pixels, limit = dominant - 30;
  for (var i = 0; i < px.length; i++) {
    px[i] = px[i] > limit ? 255 : 0;
  }
  final tmp = Uint8List(w * h);
  morphBinaryInPlace(morph, tmp, 7, 7, true);
  morphBinaryInPlace(morph, tmp, 7, 7, false);
  morphBinaryInPlace(morph, tmp, 9, 9, false);
  var best = 0.0;
  Contour? big;
  for (final c in findContours(morph, external: true)) {
    final a = contourArea(c);
    if (a > best) {
      best = a;
      big = c;
    }
  }
  if (big == null) return null;
  final r = boundingRect(big.xy);
  if (r[0] < w * 0.25 || r[1] < h * 0.25) return null;
  return r;
}

class PreparedPage {
  final Uint8List bgr; // resized to 1920 wide
  final int width, height;
  final GrayImage clahe;
  PreparedPage(this.bgr, this.width, this.height, this.clahe);
}

/// From the cleaned BGR page to homr's preprocessed image.
PreparedPage preparePage(Uint8List bgrIn, int wIn, int hIn) {
  var bgr = bgrIn, w = wIn, h = hIn;
  final crop = autocropRect(bgr, w, h);
  if (crop != null) {
    final out = Uint8List(crop[2] * crop[3] * 3);
    for (var y = 0; y < crop[3]; y++) {
      final s = ((y + crop[1]) * w + crop[0]) * 3;
      out.setRange(y * crop[2] * 3, (y + 1) * crop[2] * 3, bgr, s);
    }
    bgr = out;
    w = crop[2];
    h = crop[3];
  }
  const target = 1920;
  if (w != target) {
    final th = roundEven(h * (target / w));
    bgr = pilResizeBicubic(bgr, w, h, 3, target, th);
    w = target;
    h = th;
  }
  return PreparedPage(bgr, w, h, clahe(bgrToGray(bgr, w, h)));
}

const patchSize = 320;

/// Top-left of each patch along one axis, in both homr's splitting and merging order.
List<int> patchStarts(int size) {
  final limit = size > patchSize ? size : patchSize;
  return [for (var i = 0; i < limit; i += patchSize) i < size - patchSize ? i : size - patchSize];
}

/// Runs the model on 8 patches at a time and merges: [segment] maps a float batch to classes.
GrayImage segmentPage(GrayImage image, Uint8List Function(Float32List) segment) {
  final w = image.width, h = image.height;
  final ys = patchStarts(h), xs = patchStarts(w);
  final sum = Uint8List(w * h), weight = Uint8List(w * h);
  const area = patchSize * patchSize;
  final batch = Float32List(8 * 3 * area);
  final pending = <(int, int)>[];
  void flush() {
    if (pending.isEmpty) return;
    final out = segment(pending.length == 8 ? batch : Float32List.sublistView(batch, 0, pending.length * 3 * area));
    for (var k = 0; k < pending.length; k++) {
      final (py, px) = pending[k];
      final y0 = py < 0 ? 0 : py, x0 = px < 0 ? 0 : px;
      final y1 = py + patchSize < h ? py + patchSize : h, x1 = px + patchSize < w ? px + patchSize : w;
      for (var y = y0; y < y1; y++) {
        final src = k * area + (y - y0) * patchSize, dst = y * w;
        for (var x = x0; x < x1; x++) {
          sum[dst + x] += out[src + x - x0];
          weight[dst + x]++;
        }
      }
    }
    pending.clear();
  }

  for (final py in ys) {
    for (final px in xs) {
      final k = pending.length;
      final base = k * 3 * area;
      batch.fillRange(base, base + 3 * area, 255);
      final y0 = py < 0 ? 0 : py, x0 = px < 0 ? 0 : px;
      final y1 = py + patchSize < h ? py + patchSize : h, x1 = px + patchSize < w ? px + patchSize : w;
      for (var y = y0; y < y1; y++) {
        final src = y * w;
        final dst = (y - y0) * patchSize;
        for (var x = x0; x < x1; x++) {
          final v = image.pixels[src + x].toDouble();
          final q = dst + x - x0;
          batch[base + q] = v;
          batch[base + area + q] = v;
          batch[base + 2 * area + q] = v;
        }
      }
      pending.add((py, px));
      if (pending.length == 8) flush();
    }
  }
  flush();
  final classes = Uint8List(w * h);
  for (var i = 0; i < classes.length; i++) {
    final wt = weight[i];
    classes[i] = wt == 1 ? sum[i] : sum[i] ~/ (wt == 0 ? 1 : wt);
  }
  return GrayImage(w, h, classes);
}

/// The five masks and the page image after homr's noise filter. [symbols] is every music mark (stems and rests,
/// noteheads, clefs and keys, staff lines, other symbols such as dynamics), 1 where marked.
class Masks {
  final GrayImage image, stems, notehead, clefs, staff, symbols;
  Masks(this.image, this.stems, this.notehead, this.clefs, this.staff, this.symbols);
}

/// `filter_predictions` and `make_lines_stronger`. [classes]: 1 stems, 2 notehead, 3 clefs, 4 staff, 5 symbols.
Masks masksOf(GrayImage classes, GrayImage imageIn) {
  final w = classes.width, h = classes.height, n = w * h;
  final c = Uint8List.fromList(classes.pixels);
  var image = imageIn;
  final staff255 = Uint8List(n);
  for (var i = 0; i < n; i++) {
    if (c[i] == 4) staff255[i] = 255;
  }
  final m = h ~/ 20, nn = w ~/ 20;
  if (m == 0 || nn == 0) throw CvError('page too small for the noise grid');
  final rows = (h + m - 1) ~/ m, cols = (w + nn - 1) ~/ nn;
  final grid = Uint8List(rows * cols);
  for (var i = 0; i < rows; i++) {
    final y1 = i * m;
    for (var j = 0; j < cols; j++) {
      final x1 = j * nn;
      grid[i * cols + j] =
          tileNoise(staff255, w, x1, y1, (x1 + nn < w ? x1 + nn : w) - x1, (y1 + m < h ? y1 + m : h) - y1).toInt() &
          255;
    }
  }
  const limit = 50;
  final keep = Uint8List(rows * cols);
  var filtered = 0;
  for (var i = 0; i < rows; i++) {
    for (var j = 0; j < cols; j++) {
      final neighbor =
          (i > 0 && grid[(i - 1) * cols + j] > limit) ||
          (j > 0 && grid[i * cols + j - 1] > limit) ||
          (i < rows - 1 && grid[(i + 1) * cols + j] > limit) ||
          (j < cols - 1 && grid[i * cols + j + 1] > limit);
      if (grid[i * cols + j] > limit && neighbor) {
        filtered++;
      } else {
        keep[i * cols + j] = 1;
      }
    }
  }
  if (filtered > 0 && filtered / (rows * cols) <= 0.5) {
    final px = Uint8List.fromList(imageIn.pixels);
    for (var y = 0; y < h; y++) {
      final i = y ~/ m;
      for (var x = 0; x < w; x++) {
        if (keep[i * cols + x ~/ nn] == 0) {
          c[y * w + x] = 0;
          px[y * w + x] = 0;
        }
      }
    }
    image = GrayImage(w, h, px);
  }
  GrayImage mask(int k) {
    final o = Uint8List(n);
    for (var i = 0; i < n; i++) {
      if (c[i] == k) o[i] = 1;
    }
    return GrayImage(w, h, o);
  }

  final staffDilated = dilate(mask(4), ellipseKernel(1, 2));
  final symbols = Uint8List(n);
  for (var i = 0; i < n; i++) {
    if (c[i] != 0 && c[i] != 4) symbols[i] = 1;
  }
  return Masks(image, mask(1), mask(2), mask(3), staffDilated, GrayImage(w, h, symbols));
}
