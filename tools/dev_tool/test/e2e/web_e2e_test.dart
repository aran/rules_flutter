@Tags(['e2e', 'web'])
import 'dart:convert';

import 'package:test/test.dart';

import 'dev_tool_e2e_harness.dart';

/// The app under test.
const _app = E2eApp('apps', 'web_example');

/// Overrides the `-c dbg` a `--hot` run asks for (bazel takes the last
/// occurrence of a flag), so the build succeeds and emits no
/// `_dev_config.json` — the artifact the whole DDC dev loop hangs off.
///
/// fastbuild rather than opt on purpose: it is the configuration
/// `bazel test //...` already populates in this workspace, so the negative
/// tests below cost a cache hit instead of a release web compile.
const _notDebug = ['--build-arg=--compilation_mode=fastbuild'];

void main() {
  final workspace = _app.moduleRoot;

  group('Web/Chrome startup failures', () {
    // What this whole group exists for: a tool that warns on stderr and then
    // falls back to serving the stale bazel bundle launches Chrome, renders the
    // app and reports `app.started` — with no DWDS, no VM service, no hot
    // reload, no DevTools and no app console. It looks like a healthy run and
    // cannot be debugged or reloaded at all.
    test(
      'a web target built without -c dbg ends the run, naming the cause',
      () async {
        final dt = await startDevTool(
          workspace: workspace,
          target: '//web_example:app_wasm',
          device: 'chrome',
          extraArgs: _notDebug,
        );

        final failure = await dt.waitForStderr(
          '_dev_config.json',
          timeout: const Duration(minutes: 4),
        );
        // LOG_FORMAT=json is on (the harness sets it), so the line a machine
        // consumer reads must be a record with a level — not loose prose.
        final record = json.decode(failure) as Map<String, dynamic>;
        expect(record['level'], 'SEVERE');
        expect(record['error'], contains('-c dbg'));

        // And a --machine client is told why, rather than watching the
        // JSON-RPC stream stop mid-run with no final event.
        final logMessage = await dt.waitForEvent(
          'daemon.logMessage',
          timeout: const Duration(seconds: 30),
        );
        final params = logMessage['params'] as Map<String, dynamic>;
        expect(params['level'], 'error');
        expect(params['message'], contains('_dev_config.json'));

        expect(
          await dt.exitCodeWithin(
            const Duration(seconds: 30),
            stillRunning: 'the run failed to start but did not exit',
          ),
          isNot(0),
        );
        // Nothing reached the point of claiming a running app.
        expect(
          dt.events.map((e) => e['event']),
          isNot(contains('app.started')),
        );
      },
    );

    test(
      '--allow-no-vm-service runs the same build anyway, degraded',
      () async {
        final dt = await startDevTool(
          workspace: workspace,
          target: '//web_example:app_wasm',
          device: 'chrome',
          extraArgs: [..._notDebug, '--allow-no-vm-service'],
        );

        await dt.waitForEvent(
          'app.started',
          timeout: const Duration(minutes: 4),
        );
        // The one line that says which flag is keeping this run alive, and
        // what it gave up for it.
        final degraded = json.decode(
          await dt.waitForStderr(
            'web_dev_server_failed',
            timeout: const Duration(seconds: 30),
          ),
        ) as Map<String, dynamic>;
        expect(degraded['level'], 'WARNING');
        expect(degraded['flag'], '--allow-no-vm-service');
        expect(degraded['error'], contains('_dev_config.json'));

        // And the reload surface reports the real reason rather than a
        // generic "no frontend server".
        final reload = await dt.sendCommand(1, 'app.hotReload');
        expect(reload['result']?['error'], contains('hot reload unavailable'));

        await dt.sendCommand(2, 'daemon.shutdown');
      },
    );
  });

  group('Web/Chrome e2e', () {
    // Two facts a `--wasm` run has to state. It has the `app.*` agent surface
    // even though dart2wasm leaves no VM service: the debug bundle's page
    // bridge is driven over the DevTools protocol, so the command list must
    // offer it. And the address has to be announced: this tool launches Chrome
    // with its own scratch profile, `--web-run-headless` gives it no window,
    // and the address is otherwise recoverable only from that process's argv.
    test('a WASM run says where the app is, and offers the agent surface', () async {
      final dt = await startDevTool(
        workspace: workspace,
        target: '//web_example:app_wasm',
        device: 'chrome',
        extraArgs: const ['--wasm'],
      );

      final launched = await dt.waitForEvent(
        'app.webLaunchUrl',
        timeout: const Duration(minutes: 4),
      );
      final params = launched['params'] as Map<String, dynamic>;
      expect(params['url'], startsWith('http://'));
      expect(params['launched'], isTrue);
      expect(params['appId'], isNotEmpty);
      // And where to drive the browser from: Chrome picks the port, so this is
      // the only place a client can learn it.
      final cdpPort = params['cdpPort'];
      expect(cdpPort, isA<int>());
      expect(
        params['webSocketDebuggerUrl'],
        startsWith('ws://127.0.0.1:$cdpPort/devtools/page/'),
      );

      await dt.waitForEvent('app.started', timeout: const Duration(minutes: 4));

      // The surface is offered, not refused one command at a time.
      expect(dt.commands, contains('app.getText'));
      expect(dt.commands, contains('app.dumpWidgetTree'));
      expect(dt.commands, contains('app.restart'));
      // Hot reload stays refused, with the reason, rather than restarting.
      expect(dt.commands, contains('app.hotReload'));

      // A screenshot waits for the app to go idle first, through the page
      // bridge, so the header says it did.
      final appId = params['appId']! as String;
      await dt.nativeScreenshotWhenOnScreen(appId);
      final shot = await dt.httpNativeScreenshotReply(appId);
      expect(shot.settled, 'yes', reason: shot.detail);

      await dt.sendCommand(2, 'daemon.shutdown');
    }, timeout: const Timeout(Duration(minutes: 6)));

    // The agent surface on a dart2wasm bundle, which has no VM service: every
    // call travels over the DevTools protocol to the bridge the debug build's
    // generated main installs. Restart is a rebuild plus a page reload, so the
    // last step proves the channel finds the bridge again on the new document.
    test('a WASM run is driven through the agent commands', () async {
      final dt = await startDevTool(
        workspace: workspace,
        target: '//web_example:app_wasm',
        device: 'chrome',
        extraArgs: const ['--wasm', '--web-run-headless'],
      );
      await dt.waitForEvent('app.started', timeout: const Duration(minutes: 4));
      final appId = dt.appId!;
      await dt.waitForHttpControl();

      final ready = await dt.httpCommand('app.waitFor', {
        'appId': appId,
        'key': 'keys_field',
        'timeoutMs': '60000',
      });
      expect(ready['error'], isNull, reason: 'keys_field: ${ready['error']}');

      final tree = await dt.httpCommand('app.dumpWidgetTree', {'appId': appId});
      expect(tree['error'], isNull, reason: '${tree['error']}');
      expect(tree['result'].toString(), contains('keys_field'));

      final semantics = await dt.httpCommand('app.dumpSemanticsTree', {
        'appId': appId,
      });
      expect(semantics['error'], isNull, reason: '${semantics['error']}');
      expect(semantics['result']?['text'], contains('Increment'));

      var submitted = await dt.httpCommand('app.getText', {
        'appId': appId,
        'key': 'keys_submitted',
      });
      expect(submitted['error'], isNull, reason: '${submitted['error']}');
      expect(submitted['result']?['text'], 'submitted: ');

      // A tap whose effect reads back: the counter shows 1 afterwards.
      final tap = await dt.httpCommand('app.tap', {
        'appId': appId,
        'tooltip': 'Increment',
      });
      expect(tap['error'], isNull, reason: 'app.tap: ${tap['error']}');
      final counted = await dt.httpCommand('app.waitFor', {
        'appId': appId,
        'text': '1',
        'timeoutMs': '10000',
      });
      expect(counted['error'], isNull, reason: 'counter: ${counted['error']}');

      // Typed text, read back after the field submits it.
      await dt.httpCommand('app.tap', {'appId': appId, 'key': 'keys_field'});
      final typed = await dt.httpCommand('app.enterText', {
        'appId': appId,
        'key': 'keys_field',
        'text': 'wasm',
      });
      expect(typed['error'], isNull, reason: 'enterText: ${typed['error']}');
      final enter = await dt.httpCommand('app.pressKey', {
        'appId': appId,
        'key': 'Enter',
      });
      expect(enter['error'], isNull, reason: 'pressKey: ${enter['error']}');
      expect(enter['result']?['settled'], 'yes', reason: '${enter['result']}');
      submitted = await dt.httpCommand('app.getText', {
        'appId': appId,
        'key': 'keys_submitted',
      });
      expect(submitted['result']?['text'], 'submitted: wasm');

      final shot = await dt.httpNativeScreenshotReply(appId);
      expect(shot.settled, 'yes', reason: shot.detail);
      expectRendered(shot.bytes, what: 'the driven WASM app');

      // A restart reloads the page: state is gone and the bridge is installed
      // afresh, which the next command has to wait for and find.
      final restart = await dt.httpCommand('app.restart', {
        'appId': appId,
        'fullRestart': true,
      });
      expect(
        restart['error'],
        isNull,
        reason: 'app.restart: ${restart['error']}',
      );
      final after = await dt.httpCommand('app.getText', {
        'appId': appId,
        'key': 'keys_submitted',
      });
      expect(after['error'], isNull, reason: '${after['error']}');
      expect(after['result']?['text'], 'submitted: ');

      await dt.sendCommand(1, 'daemon.shutdown');
    }, timeout: const Timeout(Duration(minutes: 8)));

    test('WASM screenshot via HTTP control channel', () async {
      final dt = await startDevTool(
        workspace: workspace,
        target: '//web_example:app_wasm',
        device: 'chrome',
      );

      await dt.waitForEvent('app.started');
      final http = await dt.waitForHttpControl();
      expect(http, isNotNull);

      // Asked the instant the channel is up, with no sleep in front of it —
      // which is when an agent acting on `app.started` asks, and the moment the
      // endpoint has to get right. A browser's VM service is handed over by
      // DWDS *after* that event, so the settle has to wait for the handover
      // rather than read the field once and capture a page that has not
      // painted. A 200 and a valid PNG say nothing about that: the picture
      // comes back either way.
      final shot = await dt.httpNativeScreenshotReply(dt.appId!);
      expect(shot.settled, 'yes', reason: shot.detail);
      expectRendered(shot.bytes, what: 'the WASM app captured on app.started');

      await dt.sendCommand(1, 'daemon.shutdown');
    });

    test('JS screenshot via HTTP control channel', () async {
      final dt = await startDevTool(
        workspace: workspace,
        target: '//web_example:app_js',
        device: 'chrome',
      );

      final launched = await dt.waitForEvent('app.webLaunchUrl');
      await dt.waitForEvent('app.started');
      final http = await dt.waitForHttpControl();
      expect(http, isNotNull);

      // `//:app_js` declares `base_href = "/web_example_js/"`, so this is also
      // the case that a page served under a base path boots. Every file the
      // page loads resolves under that path; a server answering from `/`
      // instead leaves the page blank with DWDS never attaching, which this
      // test used to accept as a fixture limitation.
      final url = (launched['params'] as Map<String, dynamic>)['url'] as String;
      expect(Uri.parse(url).path, '/web_example_js/');
      final shot = await dt.httpNativeScreenshotReply(dt.appId!);
      expect(shot.settled, 'yes', reason: shot.detail);
      expectRendered(shot.bytes, what: 'the JS app served under its base href');

      await dt.sendCommand(1, 'daemon.shutdown');
    });

    // `daemon.shutdown` is one of only two documented ways to end a run, and
    // the only one an agent driving `--machine` has that is not "kill it".
    // A run can answer `{"message":"shutdown"}`, emit `app.stop` and still
    // leave the process alive — DWDS's debug-extension backend can hold a
    // listening socket past `Dwds.stop()`, and a listening socket keeps the
    // Dart VM up. Asserting on the answer alone cannot see that, so this
    // asserts on the exit.
    test('daemon.shutdown ends the process, not just the app', () async {
      final dt = await startDevTool(
        workspace: workspace,
        target: '//web_example:app_js',
        device: 'chrome',
      );

      await dt.waitForEvent('app.started');
      final response = await dt.sendCommand(1, 'daemon.shutdown');
      expect(response['result']?['message'], 'shutdown');

      final code = await dt.exitCodeWithin(
        const Duration(seconds: 20),
        stillRunning:
            'daemon.shutdown was answered but the process did not exit. '
            'Something the run owns is still holding the VM open',
      );
      expect(code, 0);
    });

    // The same guard, with the shutdown landing between the DDC dev loop's
    // assembly and the browser's launch. The module server is bound by then
    // and the launch the shutdown abandons never returns an app, so nothing the
    // launched app owns is what releases it. A web-server port left listening
    // on `localhost` keeps the process up after it has answered.
    test(
      'daemon.shutdown before the browser is up ends the process too',
      () async {
        final dt = await startDevTool(
          workspace: workspace,
          target: '//web_example:app_js',
          device: 'chrome',
        );

        // The last thing assembly says before the launch begins.
        await dt.waitForStderr(
          'frontend_server_ready',
          timeout: const Duration(minutes: 6),
        );
        final response = await dt.sendCommand(1, 'daemon.shutdown');
        expect(response['result']?['message'], 'shutdown');

        final code = await dt.exitCodeWithin(
          const Duration(seconds: 20),
          stillRunning:
              'daemon.shutdown landed before the browser was up and was '
              'answered, but the process did not exit. Something the run '
              'bound before the launch is still holding the VM open',
        );
        expect(code, 0);
      },
      timeout: const Timeout(Duration(minutes: 10)),
    );
  });
}
