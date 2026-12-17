/// The on-device converter: a PDF in, the song JSON out. Pages go one at a time through a page isolate
/// (render, segment, find staffs, crop them, OCR the staff labels); staff workers, each an isolate with its
/// own encoder and decoder, read the crops; each finished page is saved to the work directory and its
/// buffers dropped; the back half runs at the end from the saved pages. A restart skips saved pages.
/// How many workers run is up to [SpeedPolicy]; what is read never depends on it.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:omr_native/omr_native.dart';

import 'back/head_match.dart';
import 'back/back.dart';
import 'back/reread.dart' show extendStaffEnds;
import 'back/labels.dart' show labelStrips;
import 'back/page_layout.dart';
import 'front/front.dart';
import 'front/navigation.dart';
import 'front/staff_image.dart' show recognitionStaffStart;
import 'front/vocab.dart';
import 'pdf_pages.dart';
import 'speed_policy.dart';
import 'types.dart';

/// Intra-op threads of every encoder and decoder session, fixed for a whole conversion: the thread count
/// changes the transformer's float sums (3 flipped tokens on the Mac; 0, 1, 2 and 4-8 matched Python).
const staffThreads = 2;

/// Bumped when the saved page format or anything that changes a page's reading changes, so a resume
/// never mixes pages read differently.
const _formatVersion = 9;

/// The three models and how they run. Every staff worker opens [encoder] and [decoder] the same way.
class ConvertModels {
  final String segnet, encoder, decoder;
  final OmrModel model;

  /// OxSession compute units: 0 CPU, 1 CoreML CPU+GPU, 2 CoreML all, 3 CoreML CPU only, 4 CoreML CPU+Neural Engine.
  final int segnetCompute, encoderCompute, decoderCompute;
  final int threads;

  /// Patches per segmentation call. Memory grows with it (on the Mac with CoreML: 1 patch +0.2 GB, 2 +0.35 GB,
  /// 8 +1.3 GB) and the classes do not change (0 of 5.2 M pixels differ between 1, 2, 4 and 8 on the Mac).
  final int segnetBatch;

  /// Where CoreML keeps compiled models between runs; null compiles on every open.
  final String? coremlCache;

  /// The bridge library on a Mac ([OxSession.libraryPath]); null on iOS, where it is linked in.
  final String? library;

  /// Pages read with the segmentation model on another compute unit still count when resuming.
  /// The app moves it off the GPU while it runs in the background, where iOS refuses GPU work.
  final bool resumeAnySegnetCompute;

  const ConvertModels(
    this.segnet,
    this.encoder,
    this.decoder, {
    this.model = OmrModel.m396,
    this.segnetCompute = 1,
    this.segnetBatch = 2,
    this.encoderCompute = 0,
    this.decoderCompute = 0,
    this.threads = staffThreads,
    this.coremlCache,
    this.library,
    this.resumeAnySegnetCompute = false,
  });

  /// Every isolate that calls the bridge does this first: statics are per isolate.
  void useLibrary() {
    if (library != null) OxSession.libraryPath = library;
  }

  OxSession openSegnet() => OxSession.open(segnet, compute: segnetCompute, cacheDir: coremlCache);
  StaffModels openStaff() {
    final enc = OxSession.open(encoder, compute: encoderCompute, threads: threads, cacheDir: coremlCache);
    OxSession? dec;
    try {
      dec = OxSession.open(decoder, compute: decoderCompute, threads: threads, cacheDir: coremlCache);
      final v = model.vocab;
      final expected = [
        v.rhythm.length,
        v.pitch.length,
        v.lift.length,
        v.position.length,
        v.articulation.length,
        v.slur.length,
      ];
      final actual = dec.decoderHeads();
      if ([for (var i = 0; i < expected.length; i++) actual[i] != expected[i]].contains(true)) {
        throw StateError('decoder heads $actual do not match ${model.name} vocabulary $expected: $decoder');
      }
      return StaffModels(enc, dec, v);
    } catch (_) {
      enc.close();
      dec?.close();
      rethrow;
    }
  }

  String get key => '${model.name}/$segnetCompute/$encoderCompute/$decoderCompute/$threads';

  /// What saved pages must have been read with to be reused.
  String get resumeKey => resumeAnySegnetCompute ? '${model.name}/*/$encoderCompute/$decoderCompute/$threads' : key;

  /// Whether pages saved under [saved] (a [resumeKey], or a [key] from before the compute unit
  /// could change) may be reused.
  bool sameResumeKey(Object? saved) {
    if (saved is! String) return false;
    final parts = saved.split('/');
    if (resumeAnySegnetCompute && parts.length == 5) parts[1] = '*';
    return parts.join('/') == resumeKey;
  }

  /// Segments [patches] (any number) [segnetBatch] at a time.
  Uint8List segmentIn(OxSession seg, Float32List patches) {
    const area = 320 * 320;
    final k = patches.length ~/ (3 * area);
    if (k <= segnetBatch) return seg.segment(patches);
    final out = Uint8List(k * area);
    for (var i = 0; i < k; i += segnetBatch) {
      final e = i + segnetBatch < k ? i + segnetBatch : k;
      out.setAll(i * area, seg.segment(Float32List.sublistView(patches, i * 3 * area, e * 3 * area)));
    }
    return out;
  }
}

class ConvertProgress {
  final int pagesDone, pagesTotal, stavesDone, workers;
  const ConvertProgress(this.pagesDone, this.pagesTotal, this.stavesDone, this.workers);
}

class CancelToken {
  final _done = Completer<void>();
  bool get cancelled => _done.isCompleted;
  void cancel() {
    if (!_done.isCompleted) _done.complete();
  }

  /// Completes on [cancel].
  Future<void> get whenCancelled => _done.future;
}

class ConvertCancelled implements Exception {
  @override
  String toString() => 'conversion cancelled';
}

/// Where the policy's readings come from.
abstract class SignalSource {
  DeviceReading read();
}

/// The device's signals through omr_native. [budgetBytes] pretends the device has only this much memory
/// for the app (available = budget − footprint), to show how the policy behaves on a smaller device.
class DeviceSignals implements SignalSource {
  final int? budgetBytes;
  const DeviceSignals({this.budgetBytes});

  @override
  DeviceReading read() {
    final f = OxDevice.footprint().now;
    var available = OxDevice.availableMemory();
    final b = budgetBytes;
    if (b != null) {
      final left = b - f;
      available = available == null || left < available ? left : available;
    }
    return DeviceReading(
      availableBytes: available,
      footprintBytes: f,
      thermal: OxDevice.thermalState(),
      memoryWarnings: OxDevice.memoryWarnings(),
    );
  }
}

/// Timings and what the policy did, per conversion.
class ConvertStats {
  final pages = <Map<String, Object?>>[];
  final workerChanges = <List<int>>[]; // [ms since start, workers]
  final thermalSeen = <int>{};
  final plans = <String>[];
  int resumedPages = 0, peakFootprint = 0, totalMs = 0, backMs = 0, rereads = 0, memoryWaitMs = 0, warnings = 0;
  Map<int, double> rates = {};
  int maxWorkers = 0;

  Map<String, Object?> toJson() => {
    'pages': pages,
    'workerChanges': workerChanges,
    'thermalSeen': thermalSeen.toList()..sort(),
    'resumedPages': resumedPages,
    'peakFootprintMb': peakFootprint / (1 << 20),
    'totalMs': totalMs,
    'backMs': backMs,
    'rereads': rereads,
    'memoryWaitMs': memoryWaitMs,
    'memoryWarnings': warnings,
    'ratesStavesPerSecond': {for (final e in rates.entries) '${e.key}': e.value},
    'maxWorkers': maxWorkers,
    'plans': plans,
  };
}

class ConvertResult {
  final String song;
  final ConvertStats stats;
  const ConvertResult(this.song, this.stats);
}

/// Converts [source] into a song, keeping its state in [workDir] (one directory per input).
class Converter {
  final PageSource source;
  final String workDir;
  final ConvertModels models;

  /// Reads staff labels; it runs in the page isolate, next to [source].
  final StaffLabelOcr labels;
  final PageTextOcr? texts;
  final String title;

  /// The image the song shows for a page; `{page}` becomes the 1-based page number.
  final String pageImage;
  final SignalSource signals;
  final SpeedPolicy policy;
  final void Function(ConvertProgress)? onProgress;

  Converter({
    required this.source,
    required this.workDir,
    required this.models,
    required this.labels,
    this.texts,
    required this.title,
    required this.pageImage,
    this.signals = const DeviceSignals(),
    SpeedPolicy? policy,
    this.onProgress,
  }) : policy = policy ?? SpeedPolicy(maxWorkers: _defaultMaxWorkers(models.threads));

  static int _defaultMaxWorkers(int threads) {
    final n = Platform.numberOfProcessors ~/ (threads < 1 ? 1 : threads);
    return n < 1 ? 1 : n;
  }

  final stats = ConvertStats();
  final _clock = Stopwatch();

  Future<ConvertResult> run({CancelToken? cancel}) async {
    models.useLibrary();
    _clock.start();
    Directory(workDir).createSync(recursive: true);
    final pager = await _Remote.spawn(
      _pageMain,
      _PageInit(
        source,
        labels,
        texts ?? (source is PdfPages ? VisionTexts(source as PdfPages) : SavedTexts({})),
        models,
      ),
    );
    final workers = <_Worker>[];
    try {
      final info = (await pager.call(const ['info'])) as Map;
      final count = info['count'] as int;
      final sizes = [
        for (final s in (info['sizes'] as List).cast<List<dynamic>>())
          ((s[0] as num).toDouble(), (s[1] as num).toDouble()),
      ];
      _checkMeta(info['identity'] as String, count);
      final songFile = File('$workDir/song.json');
      if (songFile.existsSync()) {
        stats.resumedPages = count;
        return ConvertResult(songFile.readAsStringSync(), stats);
      }
      final saved = [for (var p = 0; p < count; p++) _isSaved(p)];
      stats.resumedPages = saved.where((s) => s).length;
      var pagesDone = stats.resumedPages, stavesDone = 0;
      final todo = [
        for (var p = 0; p < count; p++)
          if (!saved[p]) p,
      ];

      final queue = Queue<_Job>();
      var pagesInFlight = 0, pagesLeft = todo.length;
      Object? failure;
      StackTrace? failureStack;
      final changed = _Notifier();
      var plan = const SpeedPlan(1);
      var lastWorkers = -1;

      bool stopping() => failure != null || (cancel?.cancelled ?? false);
      void fail(Object e, StackTrace st) {
        failure ??= e;
        failureStack ??= st;
        changed.notify();
      }

      DeviceReading refresh() {
        final r = signals.read();
        if (r.footprintBytes > stats.peakFootprint) stats.peakFootprint = r.footprintBytes;
        stats.thermalSeen.add(r.thermal);
        final next = policy.plan(r);
        if (next.toString() != plan.toString() && stats.plans.length < 200) {
          stats.plans.add(
            '${_clock.elapsedMilliseconds} ms: $next (available ${r.availableBytes == null ? '?' : '${r.availableBytes! >> 20} MB'})',
          );
        }
        plan = next;
        if (next.unloadIdle) {
          stats.warnings++;
          pager.send(const ['unload']);
          changed.notify(); // idle workers past the plan retire
        }
        return r;
      }

      void progress() => onProgress?.call(ConvertProgress(pagesDone, count, stavesDone, workers.length));

      void noteWorkers() {
        if (workers.length != lastWorkers) {
          lastWorkers = workers.length;
          stats.workerChanges.add([_clock.elapsedMilliseconds, workers.length]);
          if (workers.length > stats.maxWorkers) stats.maxWorkers = workers.length;
        }
      }

      void finishPage(_PageWork w) {
        _savePage(w.page, PageReading(w.image, w.staffs, w.symbols), w.size, w.labels, w.navigation);
        pagesDone++;
        pagesInFlight--;
        pagesLeft--;
        stats.pages.add({
          'page': w.page + 1,
          'staves': w.staffs.length,
          'prepareMs': w.prepareMs,
          'ocrMs': w.navigation['ocrMs'],
          'stavesMs': w.firstStaff == null ? 0 : _clock.elapsedMilliseconds - w.firstStaff!,
          'wallMs': _clock.elapsedMilliseconds - w.started,
          'workers': w.workersSeen,
          'memoryWaitMs': w.waitedMs,
        });
        progress();
        changed.notify();
      }

      late Future<void> Function() ensureWorkers;

      Future<void> workerLoop(_Worker w) async {
        try {
          while (true) {
            if (stopping() || pagesLeft == 0 || workers.indexOf(w) >= plan.workers) {
              // Done, failed, cancelled, or one worker too many now: close this worker's models.
              workers.remove(w);
              noteWorkers();
              await w.remote.close();
              changed.notify();
              return;
            }
            if (queue.isEmpty) {
              await changed.next();
              continue;
            }
            final job = queue.removeFirst();
            refresh();
            if (plan.pause > Duration.zero) await Future<void>.delayed(plan.pause);
            final busy = workers.where((x) => x.busy).length + 1;
            w.busy = true;
            job.work.firstStaff ??= _clock.elapsedMilliseconds;
            if (workers.length > job.work.workersSeen) job.work.workersSeen = workers.length;
            final t = Stopwatch()..start();
            final symbols =
                (await w.remote.call([
                      'read',
                      TransferableTypedData.fromList([job.crop]),
                    ]))
                    as List<StaffSymbol>;
            w.busy = false;
            job.work.symbols[job.staff] = symbols;
            final r = refresh();
            if (w.warm) policy.staffDone(busy, t.elapsed, r);
            w.warm = true;
            stavesDone++;
            if (--job.work.remaining == 0) finishPage(job.work);
            progress();
            changed.notify();
            unawaited(ensureWorkers());
          }
        } catch (e, st) {
          w.busy = false;
          workers.remove(w);
          fail(e, st);
        }
      }

      var spawning = false;
      ensureWorkers = () async {
        if (spawning) return;
        spawning = true;
        try {
          while (!stopping() && queue.isNotEmpty && workers.length < plan.workers) {
            final before = signals.read().footprintBytes;
            final w = _Worker(await _Remote.spawn(_staffMain, models));
            await w.remote.call(const ['ready']);
            policy.workerLoaded(before, signals.read().footprintBytes);
            workers.add(w);
            noteWorkers();
            unawaited(workerLoop(w));
            refresh();
          }
        } catch (e, st) {
          fail(e, st);
        } finally {
          spawning = false;
        }
      };

      Future<void> pageLoop() async {
        try {
          for (final p in todo) {
            var waited = 0;
            while (true) {
              if (stopping()) return;
              final r = refresh();
              if (pagesInFlight == 0) {
                // Nothing else in flight: wait a little for memory, then go on, one page at a time.
                if (policy.waitForMemory(r) && waited < 3000) {
                  await Future<void>.delayed(const Duration(milliseconds: 250));
                  waited += 250;
                  continue;
                }
                break;
              }
              if (pagesInFlight == 1 && plan.pageAhead) break;
              await changed.next();
            }
            stats.memoryWaitMs += waited;
            final started = _clock.elapsedMilliseconds;
            final before = signals.read().footprintBytes;
            final reading = pager.call(['page', p]);
            final res = await (cancel == null
                ? reading
                : Future.any([reading, cancel.whenCancelled.then((_) => null)]));
            if (res is! Map) return;
            final rise = (res['peak'] as int) - before;
            if (pagesInFlight == 0 && workers.every((w) => !w.busy)) policy.pageMeasured(rise);
            if (res['peak'] as int > stats.peakFootprint) stats.peakFootprint = res['peak'] as int;
            final staffs = [for (final s in (res['staffs'] as List).cast<Map<String, dynamic>>()) staffOf(s)];
            final crops = [
              for (final c in res['crops'] as List)
                c == null ? null : (c as TransferableTypedData).materialize().asUint8List(),
            ];
            final w = res['w'] as int, h = res['h'] as int;
            final image = staffs.isEmpty
                ? GrayImage.blank(0, 0)
                : GrayImage(w, h, (res['image'] as TransferableTypedData).materialize().asUint8List());
            final work = _PageWork(
              p,
              image,
              staffs,
              sizes[p],
              labelsOf(res['labels'] as List),
              (res['navigation'] as Map).cast<String, dynamic>(),
              started,
              res['ms'] as int,
              waited,
            );
            pagesInFlight++;
            for (var k = 0; k < staffs.length; k++) {
              if (crops[k] == null) {
                work.symbols[k] = const [];
                work.remaining--;
              } else {
                queue.add(_Job(work, k, crops[k]!));
              }
            }
            if (work.remaining == 0) finishPage(work);
            changed.notify();
            unawaited(ensureWorkers());
          }
        } catch (e, st) {
          fail(e, st);
        }
      }

      // A cancelled run does not wait for the page in progress: on iOS a GPU call made just
      // before the app left the screen may not return until it comes back.
      unawaited(cancel?.whenCancelled.then((_) => changed.notify()));
      await pageLoop();
      while (!stopping() && pagesLeft > 0) {
        await changed.next();
      }
      changed.notify();
      while ((workers.isNotEmpty || spawning) && !(cancel?.cancelled ?? false)) {
        changed.notify();
        await changed.next(const Duration(milliseconds: 50));
      }
      if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
      if (cancel?.cancelled ?? false) throw ConvertCancelled();
      await pager.close();
      final t = Stopwatch()..start();
      final job = _BackJob(workDir, count, sizes, models, title, pageImage);
      final (song, rereads) = await Isolate.run(_backTask(job));
      stats.backMs = t.elapsedMilliseconds;
      stats.rereads = rereads;
      final peak = OxDevice.footprint().peak;
      if (peak > stats.peakFootprint) stats.peakFootprint = peak;
      stats.totalMs = _clock.elapsedMilliseconds;
      stats.rates = Map.of(policy.rates);
      return ConvertResult(song, stats);
    } finally {
      // Each isolate closes its models and exits once its current call returns. Killing it
      // would leave its native sessions (hundreds of MB) open until the app quits.
      for (final w in List.of(workers)) {
        w.remote.release();
      }
      pager.release();
    }
  }

  File _pageJson(int p) => File('$workDir/page${p + 1}.json');
  File _pageGray(int p) => File('$workDir/page${p + 1}.gray');

  /// A page counts as saved only when its JSON (written last, by rename) and, for a page with staffs,
  /// its image of the right size are there.
  bool _isSaved(int p) {
    final j = _pageJson(p);
    if (!j.existsSync()) return false;
    try {
      final m = jsonDecode(j.readAsStringSync()) as Map<String, dynamic>;
      if (!m.containsKey('texts') || !m.containsKey('navGlyphs') || !m.containsKey('voltaLines')) return false;
      if ((m['staffs'] as List).isEmpty) return true;
      final g = _pageGray(p);
      return g.existsSync() && g.lengthSync() == (m['w'] as int) * (m['h'] as int);
    } on FormatException {
      return false;
    }
  }

  void _savePage(
    int p,
    PageReading r,
    (double, double) size,
    List<List<LabelBox>> labels,
    Map<String, dynamic> navigation,
  ) {
    if (r.staffs.isNotEmpty) writeAtomic(_pageGray(p), r.image.pixels);
    writeAtomic(
      _pageJson(p),
      utf8.encode(
        jsonEncode({
          ...pageJsonOf(r),
          'pageSize': [size.$1, size.$2],
          'labels': labelsJson(labels),
          ...navigation,
        }),
      ),
    );
  }

  /// Starts over when the work directory holds another input or another way of reading.
  void _checkMeta(String identity, int count) {
    final meta = {'identity': identity, 'pages': count, 'version': _formatVersion, 'models': models.resumeKey};
    final f = File('$workDir/meta.json');
    if (f.existsSync()) {
      try {
        final old = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        if (old['identity'] == identity &&
            old['pages'] == count &&
            old['version'] == _formatVersion &&
            models.sameResumeKey(old['models'])) {
          if (old['models'] != models.resumeKey) f.writeAsStringSync(jsonEncode(meta));
          return;
        }
      } on FormatException {
        // rewritten below
      }
    }
    for (final e in Directory(workDir).listSync()) {
      e.deleteSync(recursive: true);
    }
    writeAtomic(f, utf8.encode(jsonEncode(meta)));
  }
}

/// Writes [path] so that a reader sees the whole file or none of it.
void writeAtomic(File file, List<int> bytes) {
  final tmp = File('${file.path}.tmp');
  final raf = tmp.openSync(mode: FileMode.write);
  try {
    raf.writeFromSync(bytes);
    raf.flushSync();
  } finally {
    raf.closeSync();
  }
  tmp.renameSync(file.path);
}

// ---- saved pages ----

List<String> tokenOf(StaffSymbol s) => [s.rhythm, s.pitch, s.lift, s.position, s.slur];
StaffSymbol symbolOfToken(List<dynamic> s) =>
    StaffSymbol(s[0] as String, s[1] as String, s[2] as String, s[3] as String, s[4] as String);

Map<String, dynamic> staffJson(ScanStaff s) => {
  'grid': [
    for (final p in s.grid) [p.x, p.y, p.angle],
  ],
  'minY': s.minY,
  'maxY': s.maxY,
  'unit': s.averageUnitSize,
  if (s.recognitionStart != null) 'recognitionStart': s.recognitionStart,
  'noteHeads': [
    for (final h in s.noteHeads) [h.$1, h.$2],
  ],
};

ScanStaff staffOf(Map<String, dynamic> s) => ScanStaff(
  [
    for (final p in (s['grid'] as List).cast<List<dynamic>>())
      StaffPoint((p[0] as num).toDouble(), [
        for (final y in p[1] as List) (y as num).toDouble(),
      ], (p[2] as num).toDouble()),
  ],
  noteHeads: [
    for (final h in (s['noteHeads'] as List).cast<List<dynamic>>())
      ((h[0] as num).toDouble(), (h[1] as num).toDouble()),
  ],
  recognitionStart: (s['recognitionStart'] as num?)?.toDouble(),
);

/// A page reading as tool/front_all.dart and the golden pages spell it.
Map<String, dynamic> pageJsonOf(PageReading r) => {
  'staffs': [for (final s in r.staffs) staffJson(s)],
  'symbols': [
    for (final st in r.symbols) [for (final s in st) tokenOf(s)],
  ],
  'symbolDetails': [
    for (final st in r.symbols)
      [
        for (final s in st)
          {if (s.decoderSymbols != null) 'raw': s.decoderSymbols, if (s.liftLogits != null) 'liftLogits': s.liftLogits},
      ],
  ],
  'w': r.image.width,
  'h': r.image.height,
};

/// [vocab] names the articulation index each saved symbol's last raw decoder symbol carries.
PageReading pageReadingOf(Map<String, dynamic> j, GrayImage image, {TokenVocab? vocab}) {
  final symbols = <List<StaffSymbol>>[];
  final details = j['symbolDetails'] as List?;
  final saved = j['symbols'] as List;
  for (var k = 0; k < saved.length; k++) {
    final staff = <StaffSymbol>[];
    final tokens = saved[k] as List;
    for (var i = 0; i < tokens.length; i++) {
      final s = symbolOfToken(tokens[i] as List);
      final d = details == null ? null : details[k][i] as Map;
      final raw = (d?['raw'] as List?)?.map((v) => (v as List).cast<int>()).toList();
      staff.add(
        StaffSymbol(
          s.rhythm,
          s.pitch,
          s.lift,
          s.position,
          s.slur,
          decoderSymbols: raw,
          liftLogits: (d?['liftLogits'] as List?)?.map((v) => (v as num).toDouble()).toList(),
          articulation: vocab == null || raw == null || raw.isEmpty ? '.' : vocab.articulation[raw.last[4]],
        ),
      );
    }
    symbols.add(staff);
  }
  return PageReading(image, [for (final s in (j['staffs'] as List).cast<Map<String, dynamic>>()) staffOf(s)], symbols);
}

List<List<Map<String, Object>>> labelsJson(List<List<LabelBox>> labels) => [
  for (final boxes in labels)
    [
      for (final b in boxes)
        {
          'text': b.text,
          'score': b.score,
          'box': [
            for (final p in b.box) [p.$1, p.$2],
          ],
        },
    ],
];

List<List<LabelBox>> labelsOf(List<dynamic> raw) => [
  for (final boxes in raw.cast<List<dynamic>>())
    [
      for (final b in boxes.cast<Map<String, dynamic>>())
        LabelBox(b['text'] as String, (b['score'] as num).toDouble(), [
          for (final p in (b['box'] as List).cast<List<dynamic>>())
            ((p[0] as num).toDouble(), (p[1] as num).toDouble()),
        ]),
    ],
];

/// The labels a page saved, as the back half asks for them.
class SavedLabels implements StaffLabelOcr {
  final Map<int, List<List<LabelBox>>> pages;
  SavedLabels(this.pages);
  @override
  Future<List<List<LabelBox>>> read(int page, List<LabelStrip> strips) async => pages[page] ?? const [];
}

/// Staff labels read by Apple Vision from the page rendered at 200 dpi with its annotations, as raster.py's
/// staff_labels crops it. Runs where [pdf] is used, in the page isolate.
class VisionLabels implements StaffLabelOcr {
  final PdfPages pdf;
  VisionLabels(this.pdf);

  @override
  Future<List<List<LabelBox>>> read(int page, List<LabelStrip> strips) async {
    if (strips.isEmpty) return const [];
    final img = pdf.renderAt(page, 200 / 72, annotations: true);
    final (pageW, pageH) = pdf.pageSize(page);
    return [
      for (final s in strips)
        () {
          final (:y0, :y1, :x1) = s.pixels(img.width, img.height, pageW, pageH);
          final h = y1 - y0;
          if (h <= 0) return const <LabelBox>[];
          final crop = Uint8List(x1 * h * 3);
          for (var y = 0; y < h; y++) {
            crop.setRange(y * x1 * 3, (y + 1) * x1 * 3, img.rgb, ((y + y0) * img.width) * 3);
          }
          return [
            for (final b in OxDevice.recognizeText(crop, x1, h))
              LabelBox(b.text, b.score, [
                for (final (x, y) in b.box) LabelStrip.toPoints(x, y, y0, img.width, img.height, pageW, pageH),
              ]),
          ];
        }(),
    ];
  }
}

// ---- isolates ----

class _PageInit {
  final PageSource source;
  final StaffLabelOcr labels;
  final PageTextOcr texts;
  final ConvertModels models;
  _PageInit(this.source, this.labels, this.texts, this.models);
}

/// The page isolate: pdfium, the segmentation model and OCR, one page at a time.
Future<void> _pageMain((SendPort, _PageInit) args) async {
  final (out, init) = args;
  init.models.useLibrary();
  OxSession? segnet;
  await _serve(out, (msg) async {
    final m = msg as List;
    switch (m[0]) {
      case 'info':
        final n = init.source.pageCount;
        return {
          'count': n,
          'sizes': [
            for (var p = 0; p < n; p++) [init.source.pageSize(p).$1, init.source.pageSize(p).$2],
          ],
          'identity': init.source.identity,
        };
      case 'unload':
        segnet?.close();
        segnet = null;
        return null;
      case 'close':
        segnet?.close();
        segnet = null;
        if (init.source case final PdfPages pdf) pdf.close();
        return null;
      case 'page':
        final p = m[1] as int;
        final t = Stopwatch()..start();
        var peak = OxDevice.footprint().now;
        void sample() {
          final f = OxDevice.footprint().now;
          if (f > peak) peak = f;
        }

        final page = init.source.render(p);
        sample();
        final seg = segnet ??= init.models.openSegnet();
        final staves = pageStaves(page.rgb, page.width, page.height, (patches) {
          final c = init.models.segmentIn(seg, patches);
          sample();
          return c;
        });
        sample();
        var labels = const <List<LabelBox>>[];
        final staffs = [...staves.staffs];
        if (staffs.isNotEmpty) {
          final (pageW, pageH) = init.source.pageSize(p);
          final systems = layout([
            for (var i = 0; i < staffs.length; i++) BackStaff(staffs[i], i),
          ], Binary.of(staves.image));
          for (final system in systems) {
            for (final s in system.staves) {
              final start = recognitionStaffStart(s.staff, staves.image, system.left);
              if (start != null) {
                staffs[s.index] = ScanStaff(s.staff.grid, noteHeads: s.staff.noteHeads, recognitionStart: start);
              }
            }
          }
          labels = await init.labels.read(
            p,
            labelStrips(systems, pageW / staves.image.width, pageH / staves.image.height),
          );
        }
        final crops = [for (var k = 0; k < staffs.length; k++) staffCrop(k, staffs, staves.image)];
        sample();
        final navigation = await detectPageNavigation(
          image: staves.image,
          staffs: staves.staffs,
          pageSize: init.source.pageSize(p),
          page: p,
          ocr: init.texts,
          symbols: staves.symbols,
        );
        return {
          'navigation': {...navigation.toJson(), if (staves.heads case final heads?) 'heads': packHeads(heads)},
          'staffs': [for (final s in staffs) staffJson(s)],
          'crops': [
            for (final c in crops) c == null ? null : TransferableTypedData.fromList([c]),
          ],
          'image': staves.staffs.isEmpty ? null : TransferableTypedData.fromList([staves.image.pixels]),
          'w': staves.image.width,
          'h': staves.image.height,
          'labels': labelsJson(labels),
          'ms': t.elapsedMilliseconds,
          'peak': peak,
        };
    }
    throw ArgumentError('unknown page request ${m[0]}');
  });
}

/// A staff worker: its own encoder and decoder, opened at start.
Future<void> _staffMain((SendPort, ConvertModels) args) async {
  final (out, models) = args;
  models.useLibrary();
  StaffModels? staff;
  await _serve(out, (msg) async {
    final m = msg as List;
    switch (m[0]) {
      case 'ready':
        staff ??= models.openStaff();
        return null;
      case 'read':
        final s = staff ??= models.openStaff();
        final crop = (m[1] as TransferableTypedData).materialize().asUint8List();
        return s.readCrop(crop);
      case 'close':
        staff?.encoder.close();
        staff?.decoder.close();
        staff = null;
        return null;
    }
    throw ArgumentError('unknown staff request ${m[0]}');
  });
}

/// Answers requests one at a time until 'close'.
Future<void> _serve(SendPort out, Future<Object?> Function(Object? msg) handle) async {
  final inbox = ReceivePort();
  out.send(inbox.sendPort);
  await for (final raw in inbox) {
    final [id as int, body] = raw as List;
    try {
      out.send([id, true, await handle(body)]);
    } catch (e, st) {
      out.send([id, false, '$e\n$st']);
    }
    if (body is List && body.isNotEmpty && body[0] == 'close') break;
  }
  inbox.close();
}

class _RemoteError implements Exception {
  final String message;
  _RemoteError(this.message);
  @override
  String toString() => message;
}

/// The coordinator's end of an isolate started with [_serve].
class _Remote {
  final SendPort _port;
  final ReceivePort _inbox;
  final _waiting = <int, Completer<Object?>>{};
  var _next = 0;
  _Remote(this._port, this._inbox);

  static Future<_Remote> spawn<T>(Future<void> Function((SendPort, T)) entry, T init) async {
    final inbox = ReceivePort();
    await Isolate.spawn(entry, (inbox.sendPort, init), onError: inbox.sendPort, errorsAreFatal: true);
    final first = Completer<SendPort>();
    late _Remote remote;
    inbox.listen((m) {
      if (m is SendPort) {
        first.complete(m);
      } else if (m is List && m.length == 3 && m[0] is int) {
        final c = remote._waiting.remove(m[0] as int);
        if (m[1] == true) {
          c?.complete(m[2]);
        } else {
          c?.completeError(_RemoteError(m[2] as String));
        }
      } else if (m is List && m.length == 2) {
        final e = _RemoteError('isolate failed: ${m[0]}\n${m[1]}');
        if (!first.isCompleted) first.completeError(e);
        for (final c in remote._waiting.values) {
          c.completeError(e);
        }
        remote._waiting.clear();
      }
    });
    remote = _Remote(await first.future, inbox);
    return remote;
  }

  Future<Object?> call(Object? request) {
    final id = _next++;
    final c = Completer<Object?>();
    _waiting[id] = c;
    _port.send([id, request]);
    return c.future;
  }

  void send(Object? request) => unawaited(call(request).catchError((_) => null));

  Future<void> close() async {
    try {
      await call(const ['close']).timeout(const Duration(seconds: 30));
    } finally {
      _inbox.close();
    }
  }

  /// Asks the isolate to close its models and exit after its current call, without waiting.
  void release() {
    _port.send([
      _next++,
      const ['close'],
    ]);
    _inbox.close();
  }
}

class _Worker {
  final _Remote remote;
  bool busy = false, warm = false;
  _Worker(this.remote);
}

class _PageWork {
  final int page;
  final GrayImage image;
  final List<ScanStaff> staffs;
  final (double, double) size;
  final List<List<LabelBox>> labels;
  final Map<String, dynamic> navigation;
  final int started, prepareMs, waitedMs;
  final List<List<StaffSymbol>> symbols;
  int remaining;
  int? firstStaff;
  int workersSeen = 0;
  _PageWork(
    this.page,
    this.image,
    this.staffs,
    this.size,
    this.labels,
    this.navigation,
    this.started,
    this.prepareMs,
    this.waitedMs,
  ) : symbols = List.filled(staffs.length, const []),
      remaining = staffs.length;
}

class _Job {
  final _PageWork work;
  final int staff;
  final Uint8List crop;
  _Job(this.work, this.staff, this.crop);
}

/// Wakes everything waiting for a change of state.
class _Notifier {
  var _c = Completer<void>();
  void notify() {
    if (!_c.isCompleted) _c.complete();
    _c = Completer<void>();
  }

  Future<void> next([Duration? timeout]) {
    final f = _c.future;
    return timeout == null ? f : f.timeout(timeout, onTimeout: () {});
  }
}

// ---- back half ----

class _BackJob {
  final String dir;
  final int count;
  final List<(double, double)> sizes;
  final ConvertModels models;
  final String title, pageImage;
  _BackJob(this.dir, this.count, this.sizes, this.models, this.title, this.pageImage);
}

/// Opens the staff models on the first reread only.
class _LazyStaff implements StaffReader, VariantReader, MeasureBeam {
  final ConvertModels models;

  /// Variant readings saved by tool/acc_variants.dart (page<N>.var.json), used instead of the models when present.
  final String? dir;
  final _savedPages = <int, Map<String, dynamic>?>{};
  Map<String, dynamic>? _saved(int page) => dir == null
      ? null
      : _savedPages.putIfAbsent(page, () {
          final f = File('$dir/page${page + 1}.var.json');
          return f.existsSync() ? jsonDecode(f.readAsStringSync()) as Map<String, dynamic> : null;
        });
  StaffModels? _m;
  List<PageReading> pages = const [];
  // Cache encodings for the current page only; every staff crop is encoded at most once.
  final _contexts = <int, Float32List>{};
  int? _contextPage;
  _LazyStaff(this.models, [this.dir]);
  @override
  List<StaffSymbol> read(int staffIndex, List<ScanStaff> staffs, GrayImage page) {
    final crop = staffCrop(staffIndex, staffs, page);
    return crop == null ? const [] : (_m ??= models.openStaff()).readCrop(crop);
  }

  List<StaffSymbol> readClosed(int pageIndex, int staffIndex) {
    final page = pages[pageIndex];
    final crop = staffCrop(staffIndex, page.staffs, page.image, closeInk: true);
    return crop == null ? const [] : (_m ??= models.openStaff()).readCrop(crop);
  }

  /// [copy] of the page read with its ink closed where the page is read as it is, and as it is where it is closed.
  List<StaffSymbol> readOtherInk(int pageIndex, int staffIndex, GrayImage copy) {
    final page = pages[pageIndex];
    final crop = staffCrop(staffIndex, page.staffs, copy, closeInk: !speckled(page.image));
    return crop == null ? const [] : (_m ??= models.openStaff()).readCrop(crop);
  }

  @override
  List<StaffSymbol> readVariant(int pageIndex, int staffIndex, List<ScanStaff> staffs, GrayImage page, int variant) {
    final saved = _saved(pageIndex)?['$variant'] as List?;
    if (saved != null && staffIndex < saved.length)
      return [for (final t in (saved[staffIndex] as List).cast<List<dynamic>>()) symbolOfToken(t)];
    final crop = staffCrop(staffIndex, staffs, page);
    return crop == null ? const [] : (_m ??= models.openStaff()).readCrop(cropVariant(crop, variant));
  }

  @override
  List<StaffSymbol>? decodeMeasure(int pageIndex, int staffIndex, List<StaffSymbol> prefix, int targetTicks) {
    if (_contextPage != pageIndex) {
      _contexts.clear();
      _contextPage = pageIndex;
    }
    final page = pages[pageIndex];
    final models = _m ??= this.models.openStaff();
    final context = _contexts[staffIndex] ??= () {
      final crop = staffCrop(staffIndex, page.staffs, page.image);
      return crop == null ? Float32List(0) : models.encodeCrop(crop);
    }();
    if (context.isEmpty) return null;
    final raw = <Int32List>[];
    for (final s in prefix) {
      final saved = s.decoderSymbols;
      // Old saved pages do not retain articulation or filtered lower symbols. Never guess a prefix.
      if (saved == null) return null;
      raw.addAll(saved.map(Int32List.fromList));
    }
    final decoded = models.decoder.decodeMeasure(context, raw, models.vocab.measureTicks, targetTicks);
    return decoded == null ? null : symbolsOf(decoded, vocab: models.vocab);
  }

  void close() {
    _m?.encoder.close();
    _m?.decoder.close();
  }
}

/// A closure that carries only [job] into the isolate.
Future<(String, int)> Function() _backTask(_BackJob job) =>
    () => _back(job);

Future<(String, int)> _back(_BackJob job) async {
  job.models.useLibrary();
  final pages = <PageReading>[];
  final labels = <int, List<List<LabelBox>>>{};
  final observations = <Map<String, dynamic>>[];
  for (var p = 0; p < job.count; p++) {
    final j = jsonDecode(File('${job.dir}/page${p + 1}.json').readAsStringSync()) as Map<String, dynamic>;
    final hasStaffs = (j['staffs'] as List).isNotEmpty;
    final image = hasStaffs
        ? GrayImage(j['w'] as int, j['h'] as int, File('${job.dir}/page${p + 1}.gray').readAsBytesSync())
        : GrayImage.blank(0, 0);
    pages.add(pageReadingOf(j, image, vocab: job.models.model.vocab));
    labels[p] = labelsOf(j['labels'] as List);
    observations.add(j);
  }
  final reader = _LazyStaff(job.models, job.dir)..pages = pages;
  try {
    final r = await runBack(
      pages: [for (final p in pages) extendStaffEnds(p, reader)],
      pageSizes: job.sizes,
      rereader: BlankingRereader(reader),
      variants: reader,
      beam: reader,
      readClosedStaff: reader.readClosed,
      readOtherInk: reader.readOtherInk,
      headMask: (p) {
        final saved = observations[p]['heads'] as String?;
        return saved == null ? null : unpackHeads(saved, pages[p].image.width, pages[p].image.height);
      },
      ocr: SavedLabels(labels),
      navigationPages: observations,
      title: job.title,
      pageImage: (p) => job.pageImage.replaceAll('{page}', '${p + 1}'),
    );
    writeAtomic(
      File('${job.dir}/written.json'),
      utf8.encode(jsonEncode({'measures': r.written, 'tempoMarks': r.tempoMarks})),
    );
    writeAtomic(File('${job.dir}/parts.json'), utf8.encode(jsonEncode(r.parts)));
    writeAtomic(File('${job.dir}/song.json'), utf8.encode(r.song));
    return (r.song, r.rereads);
  } finally {
    reader.close();
  }
}
