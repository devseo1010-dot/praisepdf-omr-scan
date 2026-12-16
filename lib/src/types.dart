import 'dart:typed_data';

/// 8-bit gray image, row by row. All image work in this package runs on these flat buffers in a
/// background isolate; nothing per pixel allocates.
class GrayImage {
  final int width, height;
  final Uint8List pixels;
  GrayImage(this.width, this.height, this.pixels) : assert(pixels.length == width * height);
  factory GrayImage.blank(int width, int height, [int value = 0]) =>
      GrayImage(width, height, Uint8List(width * height)..fillRange(0, width * height, value));
  int at(int x, int y) => pixels[y * width + x];
}

/// The five staff lines at one x (homr `StaffPoint`).
class StaffPoint {
  final double x;
  final List<double> y;
  final double angle;
  final double unit; // mean gap between the lines
  StaffPoint(this.x, this.y, this.angle) : unit = _meanGap(y);
  static double _meanGap(List<double> y) => (y.last - y.first) / (y.length - 1);
}

/// One staff across the page (homr `Staff`, the fields the later steps read).
class ScanStaff {
  final List<StaffPoint> grid;

  /// homr's Note symbols on this staff (`staff.symbols` after add_notes_to_staffs): (box center x,
  /// box width). The back half uses them to tell barlines from stems, so the front half must fill them.
  final List<(double, double)> noteHeads;

  /// Left edge recovered for the recognition crop. Geometry still uses the detected grid.
  final double? recognitionStart;
  ScanStaff(this.grid, {this.noteHeads = const [], this.recognitionStart});
  double get minX => grid.first.x;
  double get maxX => grid.last.x;
  late final double minY = grid.map((p) => p.y.reduce((a, b) => a < b ? a : b)).reduce((a, b) => a < b ? a : b);
  late final double maxY = grid.map((p) => p.y.reduce((a, b) => a > b ? a : b)).reduce((a, b) => a > b ? a : b);

  /// Median of the points' units, as numpy computes it.
  late final double averageUnitSize = () {
    final u = [for (final p in grid) p.unit]..sort();
    final n = u.length;
    return n.isOdd ? u[n ~/ 2] : (u[n ~/ 2 - 1] + u[n ~/ 2]) / 2;
  }();

  /// homr `Staff.get_at`: the closest grid point, if within [staffPositionTolerance] of [x].
  StaffPoint? getAt(double x) {
    var best = grid.first;
    for (final p in grid) {
      if ((p.x - x).abs() < (best.x - x).abs()) best = p;
    }
    return (best.x - x).abs() > staffPositionTolerance ? null : best;
  }
}

/// Staff line extents in source-page pixels, retaining the system's vertical order.
List<List<double>> staffLineSpans(List<ScanStaff> staves, double pageScaleY) => [
  for (final staff in staves) [staff.minY * pageScaleY, staff.maxY * pageScaleY],
];

const staffPositionTolerance = 50;

/// One symbol read from a staff, in homr's token spelling. [rhythm] is e.g. `note_8`, `clef_G2`, `barline`.
class StaffSymbol {
  final String rhythm, pitch, lift, position, slur;

  /// Original decoder symbols through this visible symbol, including preceding filtered lower symbols.
  /// Kept for exact teacher forcing; lift repairs never change these inputs.
  final List<List<int>>? decoderSymbols;
  final List<double>? liftLogits;

  /// homr's articulation token ('.', '_', 'staccato', 'accent_staccato', ...). homr writes it on
  /// the first note of a chord only.
  final String articulation;
  const StaffSymbol(
    this.rhythm,
    this.pitch,
    this.lift,
    this.position,
    this.slur, {
    this.decoderSymbols,
    this.liftLogits,
    this.articulation = '.',
  });

  /// A staccato dot, alone or with another sign (accent, tenuto, marcato). Not staccatissimo.
  bool get staccato => articulation.split('_').contains('staccato');
}

/// What the front half gives the back half for one page.
class PageReading {
  final GrayImage image; // homr's preprocessed page, the coordinates of [staffs]
  final List<ScanStaff> staffs; // top to bottom
  final List<List<StaffSymbol>> symbols; // per staff
  const PageReading(this.image, this.staffs, this.symbols);
}

/// Reads one staff from a page image with the models. The front half implements it; the back half
/// also calls it to read a garbled measure again on a page with everything else blanked.
abstract class StaffReader {
  List<StaffSymbol> read(int staffIndex, List<ScanStaff> staffs, GrayImage page);
}
