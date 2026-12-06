import 'dart:async';

/// What a [KdbxProgress] is for
enum KdbxOperation { read, save, merge, import }

/// Reports how far a long operation on a vault ([KdbxFormat.read], [KdbxFormat.save]) has got, and lets the event loop
/// run in between: the work is done in slices of about [slice], after each of which the operation waits for
/// [yieldToEventLoop], so that an app stays responsive (draws frames, reacts to input) while it opens or saves a large
/// vault.
///
/// The operation calls [due] often (once per entry, for example) and, when it is true, awaits [pause]. Fractions are
/// of the whole operation, from 0 to 1, and only ever increase.
class KdbxProgress {
  KdbxProgress({
    this.onProgress,
    this.onDone,
    this.slice = const Duration(milliseconds: 10),
    Future<void> Function()? yieldToEventLoop,
    this.yields = true,
  }) : _yield = yieldToEventLoop ?? _timerYield;

  /// Does nothing and never pauses: the operation runs as one piece, as it always used to
  KdbxProgress.none()
      : onProgress = null,
        onDone = null,
        slice = Duration.zero,
        yields = false,
        _yield = _timerYield;

  /// Called with the fraction done, at most once a slice and at the start and end of each stage
  final void Function(double fraction)? onProgress;

  /// Called once when the operation has finished, successfully or not
  final void Function()? onDone;

  /// How long to work before letting the event loop run
  final Duration slice;

  /// Whether to let the event loop run between slices at all
  final bool yields;

  final Future<void> Function() _yield;
  final Stopwatch _sinceYield = Stopwatch();
  double _reported = -1;
  bool _done = false;

  static Future<void> _timerYield() => Future<void>.delayed(Duration.zero);

  /// Whether the current slice has used up its time, so the operation should [pause]
  bool get due => yields && _sinceYield.elapsedMicroseconds >= slice.inMicroseconds;

  /// Reports [fraction] and lets the event loop run before the next slice
  Future<void> pause(double fraction) async {
    report(fraction);
    if (yields) {
      await _yield();
      _sinceYield
        ..reset()
        ..start();
    }
  }

  /// Reports [fraction] without pausing
  void report(double fraction) {
    final clamped = fraction.clamp(0.0, 1.0);
    if (clamped <= _reported) {
      return;
    }
    _reported = clamped;
    onProgress?.call(clamped);
  }

  /// Called by the operation when it starts
  void start() {
    _sinceYield
      ..reset()
      ..start();
    report(0);
  }

  /// Called by the operation when it has finished, successfully or not
  void done({required bool success}) {
    if (_done) {
      return;
    }
    _done = true;
    _sinceYield.stop();
    if (success) {
      report(1);
    }
    onDone?.call();
  }

  /// A part of the operation that goes from [from] to [to] of the whole
  KdbxProgressStage stage(double from, double to) => KdbxProgressStage._(this, from, to);
}

/// Counts the entries that a stage of [total] entries has done, for work that goes through them in an order of its own
/// (importing and merging go through groups): [tick] after each, and [pause] when it says that one is due.
class KdbxEntrySlices {
  KdbxEntrySlices(this.stage, this.total);

  final KdbxProgressStage stage;
  final int total;
  int done = 0;

  bool tick() {
    done++;
    return stage.due;
  }

  Future<void> pause() => stage.pause(done, total);
}

/// A stage of an operation: [at] maps how far the stage has got (0 to 1) to the fraction of the whole operation
class KdbxProgressStage {
  KdbxProgressStage._(this.progress, this.from, this.to);

  final KdbxProgress progress;
  final double from;
  final double to;

  double at(double stageFraction) => from + (to - from) * stageFraction.clamp(0.0, 1.0);

  bool get due => progress.due;

  Future<void> pause(int done, int total) => progress.pause(at(total == 0 ? 1 : done / total));

  void begin() => progress.report(from);

  void end() => progress.report(to);
}
