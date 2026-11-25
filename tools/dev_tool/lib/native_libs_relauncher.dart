/// Replaces the running process when a hot restart cannot do the job.
///
/// A hot restart re-runs `main()` in a fresh isolate, but the *process* is the
/// same one — and it keeps every library it has already `dlopen`ed. An app
/// bundling loose native libraries (`native_deps`) that rebuilds one of them
/// therefore restarts into the old machine code, silently and with a success
/// message. The only fix is a new process.
///
/// So `app.restart` asks here first. A fingerprint of the launched bundle's
/// loose native libraries is recorded at assembly; on each restart the bundle is
/// rebuilt and re-fingerprinted, and only a difference buys a relaunch. Apps
/// with no loose native libraries never construct one of these at all and keep
/// the instant restart path.
library;

import 'dart:async';

import 'app_log_sink.dart';
import 'command_failure.dart';
import 'hot_reload/app_instance.dart' as hr;
import 'hot_reload/reload_orchestrator.dart';
import 'logging.dart';
import 'machine_protocol.dart';
import 'native_libs_fingerprint.dart';
import 'native_libs_watch.dart';
import 'relaunch_outcome.dart';
import 'session.dart';
import 'tool_services.dart';
import 'vm_service_client.dart';

class Relauncher {
  /// The launch artifact, both to relaunch from and to fingerprint.
  final String appFile;

  /// Rebuilds the launch target. Injected rather than called directly so this
  /// is testable without bazel — and because the *launch* target is what has to
  /// be rebuilt, not the flutter_application: a platform rule reaches the
  /// flutter_application through a transition, so building it alone writes a
  /// different configuration's outputs and leaves the running bundle untouched.
  final Future<bool> Function() rebuild;

  /// Reads the fingerprint of the native libraries the tree now builds without
  /// building [rebuild]'s launch artifact, or null when the build it needed
  /// failed.
  ///
  /// For a platform whose launch artifact costs far more than the libraries in
  /// it: an APK is dexed, linked, zipped and signed, an Apple or desktop debug
  /// bundle carries the whole program's kernel, and a restart that finds
  /// its libraries unchanged needs none of that. Null for a device with no
  /// such way to read them (`Device.launchBundleParts`), so [rebuild] runs
  /// first and its bundle is read.
  ///
  /// The fingerprints it returns must be the form the `liveFingerprint` was
  /// taken in, since they are compared. [rebuild] still runs before a
  /// relaunch, because that installs the artifact.
  final Future<Map<String, String>?> Function()? probeLibs;

  /// The run's live session list — the same instance the rest of the run holds,
  /// because [DeviceSession.relaunch] swaps each session's app instance in
  /// place and everything else must see the replacement.
  final List<DeviceSession> sessions;

  final MachineProtocol protocol;

  /// The orchestrator whose units are pointed at the replacement processes.
  /// The same units, deliberately: rebuilding the orchestrator would leave
  /// the pipeline pointing at the old one.
  final ReloadOrchestrator orchestrator;

  /// The app's `flutter_assets` directory, or empty when the build produced
  /// none. Re-applied to each reconnected VM client, since a hot restart is
  /// what re-reads it.
  final String assetsDir;

  final Logger logger;

  /// What each reconnected VM client registers for the app's other clients —
  /// the same services the launch's client registered, since a relaunched
  /// app's DevTools still reloads through them. See [ToolServices].
  final ToolServices? services;

  /// Told each relaunched app's new VM service, once its client is connected:
  /// a relaunch is a new process, so whatever found the old one by its
  /// address — the Dart Tooling Daemon's list of apps, chiefly — has to be
  /// told the new one.
  final Future<void> Function(DeviceSession session, Uri vmServiceWsUri)?
  onReconnected;

  /// The fingerprint of what the running processes actually launched with.
  /// Advanced only after a successful relaunch, so a rebuild that fails leaves
  /// the next restart still knowing it has stale libraries.
  Map<String, String> _live;

  /// The reload path's view of the same libraries, re-baselined here.
  ///
  /// It tracks the files the *dev* build writes and this class tracks the
  /// launched bundle, but both describe one thing — the images the running
  /// process has mapped — and this class is the authority on it. See
  /// [_caughtUp] for when the watch is told. Null for a run with no loose
  /// native libraries, which never constructs one of these either.
  final NativeLibsWatch? nativeLibs;

  /// The libraries a native hot patch has changed in the running process, by
  /// file name. Non-empty means the process runs code its bundle does not hold,
  /// so a restart relaunches even when the rebuilt bundle matches the launched
  /// one — an edit patched in and then undone is exactly that.
  final List<String> Function()? patchedLibs;

  /// Brings the native hot patcher's snapshot up to the process a restart left
  /// running — see [_caughtUp]. [newProcess] is true after a relaunch, whose
  /// process loaded a rebuilt image and runs no patch; false when the process
  /// stayed because its bundle already matched what the tree builds.
  final Future<void> Function({required bool newProcess})? catchUpPatcher;

  /// Whether the run has started to end (`Teardown.hasRun`).
  ///
  /// A restart is not stopped by the teardown that abandons it, so it can still
  /// reach a relaunch after the run's own sessions were shut down, or between
  /// the teardown starting and it reaching them. A launch started then would
  /// leave an app on the device that nothing stops. The first launch is
  /// guarded the same way (`LaunchAbandoned`).
  final bool Function() runEnding;

  Relauncher({
    required this.appFile,
    required this.runEnding,
    required this.rebuild,
    this.probeLibs,
    required this.sessions,
    required this.protocol,
    required this.orchestrator,
    required this.assetsDir,
    required this.logger,
    this.services,
    this.onReconnected,
    required Map<String, String> liveFingerprint,
    this.nativeLibs,
    this.patchedLibs,
    this.catchUpPatcher,
  }) : _live = liveFingerprint;

  /// Rebuild, and relaunch if the native libraries moved.
  ///
  /// Answers with facts rather than a response: [RelaunchNotNeeded] leaves the
  /// caller to run the ordinary isolate restart, and the other two are what the
  /// restart's reply is built from. The words are the renderers' job.
  Future<RelaunchOutcome> relaunchIfNeeded() async {
    const buildFailed = RelaunchBuildFailed(
      'bazel build failed during restart; see build output.',
    );
    final probe = probeLibs;
    final Map<String, String> fingerprint;
    if (probe == null) {
      if (!await rebuild()) return buildFailed;
      fingerprint = await nativeLibsFingerprint(appFile);
    } else {
      final probed = await probe();
      if (probed == null) return buildFailed;
      fingerprint = probed;
    }
    final patched = patchedLibs?.call() ?? const [];
    final bundleMoved = !fingerprintsEqual(fingerprint, _live);
    if (!bundleMoved && patched.isEmpty) {
      await _caughtUp(newProcess: false);
      return const RelaunchNotNeeded();
    }
    // The bundle's own difference when it has one. Only when it has none is the
    // patch the reason — an edit patched in and then undone — and then the
    // patched libraries are what the reply has to name.
    final changed = bundleMoved ? changedLibs(_live, fingerprint) : patched;
    logger.info({
      'message': 'native_libs_changed',
      'text': 'Native libraries changed (${changed.join(', ')}); relaunching.',
      'libs': changed,
    });

    // The relaunch installs the launch artifact, so the one a probe skipped is
    // built now that a process is certain to be replaced. Where there is no
    // probe it was built above, and this is the same build, which the caller's
    // per-command cache answers without running bazel again.
    if (probe != null && !await rebuild()) return buildFailed;

    final relaunched = <DeviceSession>[];
    final failures = <String, String>{};
    // The sessions among [failures] that were stopped on purpose mid-restart.
    final abandoned = <String>{};
    // Whether every relaunched app reported a first frame, i.e. can take an
    // `app.*` command now. Reported rather than assumed: a caller that gets
    // `ready: false` knows to wait instead of reading a `Method not found` as a
    // broken agent surface.
    var allReady = true;
    for (final session in sessions) {
      if (session.appInstance.vmServiceUri == null) continue;
      // The session owns the swap: between the old process's death and the
      // replacement's arrival it must not look like the app ended, or the run's
      // transports (the HTTP control channel included) would be torn down under
      // a driver that is mid-restart.
      try {
        await session.relaunch(() async {
          // A Windows app is not asked to delete the devFS it is about to
          // lose: the old process may still hold files of it open, which
          // Windows refuses to delete. The directory goes once the process
          // has exited (see [Device.deletesDevFSAfterExit]).
          final local = session.device.deletesDevFSAfterExit;
          await session.vmClient?.disconnect(leaveDevFS: local);
          // Stopping closes the old instance's log stream, so the sink
          // attached below is the only live one — the relaunched app's output
          // never doubles up with the previous instance's.
          await session.device.stop(session.appInstance);
          if (local) await session.vmClient?.removeAbandonedDevFS();
          // Asked here, after the stop: an `app.stop`, a `daemon.shutdown` or
          // a `q` runs beside a restart and can land at any point of it.
          if (session.isShutDown || runEnding()) {
            throw RelaunchAbandoned(session.appId);
          }
          return session.device.launch(
            appFile,
            onLog: appLogSinkFor(
              protocol: protocol,
              appId: session.appId,
              deviceName: session.device.name,
              multiDevice: sessions.length > 1,
            ),
          );
        });
      } catch (e) {
        if (e is RelaunchAbandoned || session.isShutDown || runEnding()) {
          // Stopped on purpose, by whoever ended the session or the run: not
          // a failure to report, and nothing to reconnect to or announce.
          failures[session.appId] = 'the app was stopped during the restart';
          abandoned.add(session.appId);
          logger.fine({
            'message': 'relaunch_abandoned',
            'text':
                'The relaunch of ${session.appId} was abandoned: the app was '
                'stopped while it ran.',
            'appId': session.appId,
            'error': '$e',
          });
          continue;
        }
        // The old process is already gone, so this session has ended; what is
        // left to do is say why, in the log and in the restart's reply, before
        // the run ends with it. A device's launch failures are StateErrors
        // whose message is the whole account; the "Bad state: " prefix is not.
        final reason = e is StateError ? e.message : '$e';
        failures[session.appId] = reason;
        logger.severe({
          'message': 'relaunch_failed',
          'text':
              'Stopped ${session.device.name} to relaunch it on its changed '
              'native libraries, and the relaunch failed: $reason',
          'appId': session.appId,
          'device': session.device.name,
          'error': reason,
        });
        continue;
      }
      relaunched.add(session);
      allReady &= await _reconnect(session);
      // A session stopped while it reconnected has already sent `app.stop`.
      if (!session.isShutDown) protocol.appStarted(session.appId);
    }

    // Point the units at the processes that came back. A session whose VM
    // service did not return is marked disconnected, so a request naming it is
    // told why instead of failing to apply a kernel to a closed socket.
    orchestrator.syncLiveApps(_appInstances());
    if (runEnding() &&
        relaunched.isEmpty &&
        failures.isNotEmpty &&
        failures.keys.every(abandoned.contains)) {
      // The run is ending as someone asked, and took every app this restart
      // was replacing with it: the restart is answered the way any command
      // the run's end overtakes is, not as a failed relaunch.
      //
      // Only then. An `app.stop` ends one app and the run goes on, so a
      // "shutting down" (HTTP 503) would tell the client a lie about the run;
      // that restart is answered as failed, each app with the reason above.
      throw const CommandFailure.shuttingDown(
        'The app was stopped during the restart, so it was not relaunched.',
      );
    }
    if (failures.isNotEmpty) {
      // Not re-baselined: nothing running took the new libraries from this
      // attempt that the baseline could describe as a whole.
      return RelaunchFailed(changedLibs: changed, failures: failures);
    }
    _live = fingerprint;
    await _caughtUp(newProcess: true);

    return Relaunched(
      changedLibs: changed,
      ready: allReady,
      launches: {
        for (final session in relaunched) session.appId: session.launch,
      },
    );
  }

  /// Tell the reload path that the running process holds what the tree builds.
  ///
  /// The reload path decides from cheaper evidence than this class: the watch
  /// stats sources, contracts and dev-build libraries, and the patch builder
  /// compares sources against its snapshot. Both are baselined on the process,
  /// and this class is the only thing that knows when the process changes — so
  /// it re-baselines them every time it answers, not only when it relaunched.
  ///
  /// The answer that does not relaunch matters as much as the one that does.
  /// An edit can move a source and leave every bundled byte alone: a
  /// declaration added to a header that nothing defines or calls yet, a
  /// comment, a reformat. There is then no new process to make, so the
  /// isolate restart is the whole of what the edit requires — and the process
  /// it leaves running is exactly what a fresh launch from this tree would be.
  /// Views still baselined on the launch would go on calling that edit
  /// undelivered, and withhold every reload over it with advice to restart,
  /// however many restarts followed.
  ///
  /// The watch is re-read only when it has something to say, and the patcher
  /// re-snapshots only when one of its sources moved: both answer from a stat,
  /// so a restart over an untouched tree costs neither a hash nor a build.
  Future<void> _caughtUp({required bool newProcess}) async {
    final watch = nativeLibs;
    if (watch != null &&
        (newProcess || await watch.verdict() is! NativeLibsCurrent)) {
      await watch.markLive();
    }
    await catchUpPatcher?.call(newProcess: newProcess);
  }

  /// Reconnect [session] to its replacement process's VM service.
  ///
  /// Returns whether the app is ready to take commands. Connecting only proves
  /// the process is up; the caller's next move is an `app.*` command, which
  /// needs the app's service extensions registered — so this waits for the
  /// first rasterized frame, the observable that says the framework got that
  /// far. Answering before that turns the driver's first call after a relaunch
  /// into `-32601 Method not found`.
  Future<bool> _reconnect(DeviceSession session) async {
    final uri = session.appInstance.vmServiceUri;
    VmServiceClient? client;
    Object? lastConnectFailure;
    if (uri != null) {
      for (var attempt = 0; attempt < 5 && !session.isShutDown; attempt++) {
        client = VmServiceClient(services: services);
        try {
          await client.connect(uri);
          break;
        } catch (e) {
          lastConnectFailure = e;
          client = null;
          if (attempt < 4) {
            await Future<void>.delayed(const Duration(seconds: 1));
          }
        }
      }
    }
    // The session's shutdown retired the client it found, which was the old
    // one, and stopped the app; a client connected after it would be one
    // nothing retires, and it holds the process open.
    if (session.isShutDown) {
      await client?.retire(leaveDevFS: session.device.deletesDevFSAfterExit);
      return false;
    }
    session.vmClient = client;
    if (client == null || uri == null) {
      // Without this a session comes back `disconnected` with nothing anywhere
      // saying why, while the relaunch it belongs to still reports success,
      // just `ready: false`. The last failure is the one worth keeping: the
      // earlier ones are the socket not being up yet, which is the relaunch
      // working.
      logger.warning({
        'message': 'relaunch_vm_service_unreachable',
        'text': uri == null
            ? 'The relaunched ${session.appId} announced no VM service, so '
                  'there was nothing to reconnect to. The session is marked '
                  'disconnected, so commands naming it are refused rather than '
                  'applied to a closed socket.'
            : 'Reconnecting to ${session.appId} at $uri failed on all 5 '
                  'attempts; the last said: $lastConnectFailure. The session is '
                  'marked disconnected, so commands naming it are refused '
                  'rather than applied to a closed socket.',
        'appId': session.appId,
        if (uri != null) 'uri': uri.toString(),
        if (lastConnectFailure != null) 'error': '$lastConnectFailure',
      });
      return false;
    }

    final wsUri = uri.replace(
      scheme: uri.scheme == 'https' ? 'wss' : 'ws',
      path: '${uri.path}ws',
    );
    protocol.appDebugPort(session.appId, wsUri, uri);
    await onReconnected?.call(session, wsUri);
    if (assetsDir.isNotEmpty) {
      client.assetDirectory = assetsDir;
      client.devicePathsAreWindows = session.device.usesWindowsPaths;
    }
    return client.waitForFirstFrame();
  }

  List<hr.AppInstance> _appInstances() => [
    for (final session in sessions)
      if (session.vmClient != null)
        hr.VmServiceAppInstance(
          id: session.appId,
          client: session.vmClient!,
          rpcTimeout: session.device.applyTimeout,
        ),
  ];
}
