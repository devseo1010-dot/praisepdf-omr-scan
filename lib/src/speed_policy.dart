/// How fast the converter may go, decided from live readings of the device, never from its name. Only
/// speed changes: the policy picks how many staff workers run, whether the next page may start early,
/// and how long to wait between staves. It never changes what is read.
library;

/// One reading of the device's signals.
class DeviceReading {
  /// Bytes the app may still allocate before the system ends it; null where the system does not say.
  final int? availableBytes;

  /// The process's memory footprint now.
  final int footprintBytes;

  /// 0 nominal, 1 fair, 2 serious, 3 critical (NSProcessInfo.thermalState).
  final int thermal;

  /// Memory warnings so far; a rise means a new one.
  final int memoryWarnings;

  const DeviceReading({this.availableBytes, this.footprintBytes = 0, this.thermal = 0, this.memoryWarnings = 0});
}

/// What the converter should do now.
class SpeedPlan {
  /// Staff workers that should run.
  final int workers;

  /// Wait before each staff (heat). Only waiting; nothing is skipped.
  final Duration pause;

  /// The next page may be prepared while this page's staves are still read.
  final bool pageAhead;

  /// A new memory warning: close models that are not in use now.
  final bool unloadIdle;

  const SpeedPlan(this.workers, {this.pause = Duration.zero, this.pageAhead = true, this.unloadIdle = false});

  @override
  String toString() => 'workers $workers pause ${pause.inMilliseconds} ms pageAhead $pageAhead unloadIdle $unloadIdle';
}

/// Starts with one staff worker and adds one at a time while memory and heat allow, measuring how many
/// staves per second each count gives; stops adding when one more worker does not raise it by [gain].
class SpeedPolicy {
  /// Never more workers than this (cores ÷ threads per worker).
  final int maxWorkers;

  /// Keep at least this much memory free.
  final int reserveBytes;

  /// Staves measured per worker count, after each worker's first.
  final int probeStaves;

  /// One more worker must raise staves per second by this factor to stay.
  final double gain;

  /// What a worker's models and buffers cost, until measured.
  int workerBytes;

  /// What preparing one page costs at its peak, until measured.
  int pageBytes;

  SpeedPolicy({
    required this.maxWorkers,
    this.reserveBytes = 300 << 20,
    this.probeStaves = 4,
    this.gain = 1.1,
    this.workerBytes = 250 << 20,
    this.pageBytes = 700 << 20,
  });

  int _target = 1;
  int _best = 1;
  double _bestRate = 0;
  bool _settled = false;
  int? _warnings;
  bool _warned = false;
  final _samples = <Duration>[];
  final rates = <int, double>{}; // staves per second per worker count, as measured

  /// How many workers the climb settled on, or is trying.
  int get target => _target;
  bool get settled => _settled;

  /// A worker finished its models; [before] and [after] are the footprints around loading them.
  void workerLoaded(int before, int after) {
    final cost = after - before;
    if (cost > workerBytes) workerBytes = cost;
  }

  /// Preparing a page raised the footprint by [rise] at its peak.
  void pageMeasured(int rise) {
    if (rise > pageBytes) pageBytes = rise;
  }

  /// A staff finished on a warm worker. [concurrency]: workers busy when it started, itself included;
  /// [took]: from sending the crop to getting the symbols.
  void staffDone(int concurrency, Duration took, DeviceReading r) {
    if (_settled || concurrency != _target) return;
    _samples.add(took);
    if (_samples.length < probeStaves) return;
    final mean = _samples.fold(0, (a, d) => a + d.inMicroseconds) / _samples.length;
    final rate = _target * 1e6 / mean;
    rates[_target] = rate;
    _samples.clear();
    if (_target == 1 || rate >= _bestRate * gain) {
      _best = _target;
      _bestRate = rate;
      if (_target < maxWorkers && _roomForWorker(r) && r.thermal == 0 && !_warned) {
        _target++;
      } else {
        _settled = true;
      }
    } else {
      _target = _best;
      _settled = true;
    }
  }

  bool _roomForWorker(DeviceReading r) {
    final a = r.availableBytes;
    return a == null || a - workerBytes - pageBytes > reserveBytes;
  }

  /// The plan for [r]. Call it before each staff and each page.
  SpeedPlan plan(DeviceReading r) {
    var unload = false;
    if (_warnings != null && r.memoryWarnings > _warnings!) {
      // A warning: one worker fewer for good, stop climbing, no page ahead.
      unload = true;
      _warned = true;
      _settled = true;
      if (_target > 1) _target--;
      if (_best > _target) _best = _target;
    }
    _warnings = r.memoryWarnings;
    final a = r.availableBytes;
    var workers = _target;
    var ahead = !_warned;
    if (a != null) {
      if (a < reserveBytes) {
        // Short of memory: run one worker until it recovers.
        workers = 1;
        ahead = false;
      } else if (a < reserveBytes + pageBytes) {
        ahead = false;
        if (workers > 1 && a - reserveBytes < workerBytes * (workers - 1)) workers = workers - 1;
      }
    }
    var pause = Duration.zero;
    switch (r.thermal) {
      case 0:
        break;
      case 1:
        if (workers > 1) workers--;
      case 2:
        workers = 1;
        pause = const Duration(milliseconds: 500);
      default:
        workers = 1;
        pause = const Duration(seconds: 2);
        ahead = false;
    }
    if (r.thermal > 0 && !_settled) {
      // Heat means the measurement no longer shows what the device can do: stay where the climb is.
      _samples.clear();
    }
    return SpeedPlan(workers, pause: pause, pageAhead: ahead, unloadIdle: unload);
  }

  /// Before the next page when nothing is in flight: whether to wait for memory first. The converter
  /// waits a bounded time and then goes on anyway, since one page at a time is the least it can do.
  bool waitForMemory(DeviceReading r) {
    final a = r.availableBytes;
    return a != null && a < reserveBytes + pageBytes;
  }
}
