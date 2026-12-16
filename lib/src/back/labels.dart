/// Staff labels: what a person wrote left of a staff ("S", "테너", "Piano"), read by OCR from the
/// annotated page and turned into part identities.
library;

import 'package:omr_core/staff_labels.dart';

import 'page_layout.dart';
import 'py_num.dart';

/// One text box from OCR. [box] corners are in PDF points of the page.
class LabelBox {
  final String text;
  final double score;
  final List<(double, double)> box;

  /// Each character's left and right x, in the same space as [box], when OCR gave them.
  final List<(double, double)>? chars;

  /// OCR's next readings of the same text, best first (lyrics only).
  final List<String>? alts;

  /// The color its ink is printed in ([inkColor]), when the reader saw the page in color.
  final String? ink;
  const LabelBox(this.text, this.score, this.box, {this.chars, this.alts, this.ink});
}

/// The left strip of one system to read, in PDF points from the page's top left.
class LabelStrip {
  final double top, bottom, right;
  const LabelStrip(this.top, this.bottom, this.right);

  /// The pixel crop `rgb[y0:y1, :x1]` raster.py reads, for a page rendered at 200 dpi with its
  /// annotations ([pixW] x [pixH] pixels, the page [pageW] x [pageH] points).
  ({int y0, int y1, int x1}) pixels(int pixW, int pixH, double pageW, double pageH) {
    final px = pixW / pageW, py = pixH / pageH;
    final y0 = (top * py).toInt(), y1 = (bottom * py).toInt() + 1, x1 = (right * px).toInt();
    return (y0: y0 < 0 ? 0 : y0, y1: y1 > pixH ? pixH : y1, x1: x1 < 1 ? 1 : (x1 > pixW ? pixW : x1));
  }

  /// A box corner of the crop (crop pixels) as [LabelBox.box] wants it: x / px, (y + y0) / py.
  static (double, double) toPoints(double x, double y, int y0, int pixW, int pixH, double pageW, double pageH) =>
      (x / (pixW / pageW), (y + y0) / (pixH / pageH));
}

/// Reads text in the left strips of one page: renders the page at 200 dpi with its annotations,
/// crops each strip ([LabelStrip.pixels]) and OCRs it. Returns the boxes per strip, one list per
/// strip, in OCR's order. Apple Vision on the iPhone; cached boxes in tests.
abstract class StaffLabelOcr {
  Future<List<List<LabelBox>>> read(int page, List<LabelStrip> strips);
}

class StaffLabel {
  final String text;
  final String? role;
  const StaffLabel(this.text, this.role);
}

/// The strip to read for each system. [sx], [sy] map the page image to PDF points.
List<LabelStrip> labelStrips(List<PageSystem> systems, double sx, double sy) => [
  for (final s in systems)
    () {
      final unit = npMedian([for (final st in s.staves) st.unit]);
      return LabelStrip(
        (s.staves.first.minY - 1.5 * unit) * sy,
        (s.staves.last.maxY + 1.5 * unit) * sy,
        (s.left + unit) * sx,
      );
    }(),
];

/// raster.py's staff_labels after OCR: assign each box to its nearest staff, then find a label per staff.
List<List<StaffLabel>> assignLabels(List<PageSystem> systems, List<List<LabelBox>> boxesBySystem, double sy) {
  final labels = <List<StaffLabel>>[];
  for (var si = 0; si < systems.length && si < boxesBySystem.length; si++) {
    final system = systems[si].staves;
    final assigned = [for (final _ in system) <LabelBox>[]];
    for (final box in boxesBySystem[si]) {
      final y = pySum(box.box.map((p) => p.$2)) / box.box.length;
      var k = 0;
      var best = double.infinity;
      for (var i = 0; i < system.length; i++) {
        final d = (y - (system[i].minY + system[i].maxY) * sy / 2).abs();
        if (d < best) {
          best = d;
          k = i;
        }
      }
      final st = system[k];
      if ((st.minY - 1.5 * st.unit) * sy <= y && y <= (st.maxY + 1.5 * st.unit) * sy) assigned[k].add(box);
    }
    final found = <StaffLabel>[];
    for (final boxes in assigned) {
      final keyed = [
        for (var i = 0; i < boxes.length; i++)
          (boxes[i].box.map((p) => p.$1).reduce((a, b) => b < a ? b : a), i, boxes[i]),
      ]..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2 - b.$2);
      final sorted = [for (final e in keyed) e.$3];
      final joined = sorted.map((b) => b.text).join(' ');
      final role = labelRole(joined);
      if (role != null) {
        found.add(StaffLabel(joined, role));
        continue;
      }
      LabelBox? top;
      for (final b in sorted) {
        if (labelRole(b.text) != null && (top == null || b.score > top.score)) top = b;
      }
      found.add(top == null ? const StaffLabel('', null) : StaffLabel(top.text, labelRole(top.text)));
    }
    labels.add(found);
  }
  return labels;
}
