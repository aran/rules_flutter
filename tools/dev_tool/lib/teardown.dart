/// What a run owns, and the one place that lets it go.
///
/// Setup and shutdown race. `app.started` is emitted from inside the launch
/// loop, but several things a run owns are created *after* it — the frontend
/// server most of all — so a client that answers `app.started` with
/// `daemon.shutdown` reaches teardown while setup is still going. Teardown
/// written as `await frontendServer?.shutdown()` then reads a variable that has
/// not been assigned yet, finds null, and does nothing; the compiler subprocess
/// starts a moment later with no owner and its stdio pipes keep the Dart VM
/// alive for good. It reproduces every time the shutdown arrives with no
/// settle delay in front of it.
///
/// [Teardown] closes that window by inverting who remembers: a resource
/// registers its own disposer as soon as it exists, and one registered after
/// [run] has already happened is disposed immediately instead of outliving the
/// session. Disposal is in reverse registration order — the way the resources
/// were built up — and happens exactly once.
import 'dart:async';

import 'package:logging/logging.dart';

import 'phase_log.dart';

final _logger = Logger('dev_tool.teardown');

/// Await [step] for at most [bound], reporting rather than hanging on expiry.
///
/// Shutdown talks to peers this process does not control — a browser, an app's
/// VM service, a third-party service's own shutdown — and any of them can stop
/// answering. An unbounded await on one is a `flutter_bazel` that never
/// returns, so every such wait goes through here and the chain always reaches
/// the end.
///
/// Only [TimeoutException] is handled. A step that fails for its own reasons
/// still propagates: bounding a teardown is not the same decision as
/// tolerating a broken one.
///
/// On expiry the step is **abandoned, not cancelled** — Dart cannot cancel a
/// future, so whatever it holds stays held until the process exits. That is a
/// real leak, and reporting it is the point: the run is ending, so the leak is
/// reclaimed at exit, but the peer on the other side may be left in a state
/// nobody cleaned up, and a user chasing that needs to know it happened.
Future<void> boundedTeardownStep(
  String what,
  Future<void> step,
  Duration bound,
) async {
  try {
    await step.timeout(bound);
  } on TimeoutException {
    _logger.warning({
      'message': 'teardown_step_timed_out',
      'text':
          'Gave up waiting for $what after ${bound.inMilliseconds}ms and '
          'moved on, so the rest of the shutdown could finish. Whatever it '
          'was holding is released when this process exits.',
      'step': what,
      'timeoutMs': bound.inMilliseconds,
    });
  }
}

class Teardown {
  final List<({String what, Future<void> Function() dispose})> _disposers = [];

  /// The disposer [run] is waiting on, and since when. Null when none is.
  ({String what, Stopwatch since})? _current;

  /// What the teardown is waiting on right now and for how long — "the
  /// ___app_macOS session (2m 14s)" — or null when it is not waiting.
  ///
  /// Read by a forced exit, which is the moment someone has stopped waiting
  /// for a shutdown that did not end. Every disposer is either bounded or
  /// waits on something that ends, so one that is still running then is a
  /// wait that was believed to end and did not: this names it, where the
  /// process could otherwise only be seen idle with nothing to say why.
  String? get waitingOn => switch (_current) {
    null => null,
    (:final what, :final since) => '$what (${formatElapsed(since.elapsed)})',
  };

  /// The one teardown, once [run] has started it.
  Future<void>? _run;

  /// Whether [run] has already happened.
  bool get hasRun => _run != null;

  final _started = Completer<void>();

  /// Completes when [run] is first called, before anything is disposed.
  ///
  /// What a piece of work that is waiting on the run listens to, so it can stop
  /// waiting and say the run is ending rather than finish against resources
  /// being released under it. [run]'s own future is the wrong one: it completes
  /// only once everything is released, and the shutdown that started it may be
  /// waiting on that work.
  Future<void> get started => _started.future;

  /// Take ownership of [dispose], or run it now if teardown is already past.
  ///
  /// Register as soon as the resource exists, not where it is convenient: the
  /// gap between creating something and registering it is exactly the window
  /// this exists to close.
  ///
  /// [what] names the resource, completing "waiting on …": it is what
  /// [waitingOn] reports while [dispose] runs.
  Future<void> add(
    Future<void> Function() dispose, {
    required String what,
  }) async {
    if (hasRun) return dispose();
    _disposers.add((what: what, dispose: dispose));
  }

  /// Dispose everything registered, most recent first. Idempotent.
  ///
  /// A run is started from more than one place (a failure, the apps ending,
  /// the command's own way out), so every call after the first waits for the
  /// first to finish and shares its outcome: returning at once would let the
  /// process exit with an app or a bazel command still being stopped.
  ///
  /// Every disposer runs, even after one throws. The list is cleared before
  /// the loop — a disposer registered during the teardown has to be disposed
  /// as it is created, not appended to a list being iterated — so a throw part
  /// way through would otherwise abandon every disposer still pending,
  /// silently and permanently, leaving the app, the browser and the compiler
  /// behind a failing step unreleased.
  ///
  /// The first failure still propagates once the rest have run. Bounding a
  /// teardown is not the same decision as tolerating a broken one, and a
  /// caller that gets no exception is entitled to read that as "everything was
  /// released". The ones after it are reported here, because that is the only
  /// place they can be.
  Future<void> run() {
    if (_run case final running?) return running;
    // Marked as run before the first disposer is called: one that registers
    // something synchronously must find it disposed at once, not appended to
    // a list that has already been read.
    final done = Completer<void>();
    _run = done.future;
    _started.complete();
    done.complete(_dispose());
    return done.future;
  }

  Future<void> _dispose() async {
    final pending = _disposers.reversed.toList();
    _disposers.clear();
    Object? firstError;
    StackTrace? firstStack;
    for (final (:what, :dispose) in pending) {
      _current = (what: what, since: Stopwatch()..start());
      try {
        await dispose();
      } catch (error, stack) {
        if (firstError == null) {
          firstError = error;
          firstStack = stack;
        } else {
          _logger.severe({
            'message': 'teardown_step_failed',
            'text':
                'A later teardown step also failed: $error. The first failure '
                'is the one this shutdown reports.',
            'error': '$error',
            'stackTrace': '$stack',
          });
        }
      } finally {
        _current = null;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStack!);
    }
  }
}
