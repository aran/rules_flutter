/// What a run of an integration test does when something other than a test
/// fails, and the verdict it gives for the ways a suite can end: each one ends
/// the run with a reason that names its cause, instead of a hang until Bazel
/// kills the target, and a run that never started the suite never says it
/// passed.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_bazel_dev_tool/device.dart';
import 'package:flutter_bazel_dev_tool/integration/integration_runner_config.dart';
import 'package:flutter_bazel_dev_tool/integration/integration_test_run.dart';
import 'package:flutter_bazel_dev_tool/integration/suite_connectors.dart';
import 'package:flutter_bazel_dev_tool/integration/test_simulator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:vm_service/vm_service_io.dart';

import 'fake_suite_app.dart';
import 'fakes.dart';

/// What the Android SDK calls aapt2 on this host.
final _aapt2 = Platform.isWindows ? 'aapt2.exe' : 'aapt2';

/// A device whose launch is whatever the test says.
class _FakeDevice extends Device {
  _FakeDevice(this._launch);

  final Future<AppInstance> Function() _launch;
  final stopped = <AppInstance>[];
  var abandoned = 0;
  String? exitedBecause;

  @override
  Future<void> abandonLaunch() async => abandoned++;

  @override
  String get name => 'fake';

  @override
  Future<AppInstance> launch(String appPath, {AppLogListener? onLog}) =>
      _launch();

  @override
  Future<void> stop(AppInstance instance) async => stopped.add(instance);

  @override
  Future<String?> whyAppExited(AppInstance instance) async => exitedBecause;
}

const _linuxRuntime = {
  'root': 'rt/root',
  'triple': 'x86_64-linux-gnu',
  'xvfb': 'rt/runtime/Xvfb',
  'fontsConf': 'rt/fonts.conf',
};

final _config = IntegrationRunnerConfig(
  source: '_main/pkg/app_test.dart',
  family: IntegrationFamily.desktop,
  appArtifacts: const ['_main/app.zip'],
  launcher: const {},
  testDisplayName: '//pkg:app_test',
  env: const {},
);

void main() {
  late FakeSuiteApp app;
  late StringBuffer out;
  late StringBuffer err;
  setUp(() async {
    app = await FakeSuiteApp.start();
    out = StringBuffer();
    err = StringBuffer();
  });
  tearDown(() => app.stop());

  Future<int> run(
    _FakeDevice device, {
    Map<String, String> environment = const {},
    Future<Future<void> Function()> Function()? prepare,
    Stream<void> terminated = const Stream.empty(),
    IntegrationRunnerConfig? config,
    String source = 'void main() {}',
  }) => runIntegrationTest(
    config ?? _config,
    resolve: (path) => '/runfiles/$path',
    readSource: (_) => source,
    choice: DeviceChoice(
      device,
      prepare ?? () async => () async {},
      vmServiceConnector(dial: vmServiceConnectUri),
    ),
    environment: {'TEST_TIMEOUT': '60', ...environment},
    out: out,
    err: err,
    terminated: terminated,
  );

  AppInstance appRunning() =>
      AppInstance(process: FakeProcess(), vmServiceUri: app.httpUri);

  test(
    'a launch that fails fails the run, in the launch\'s own words',
    () async {
      final device = _FakeDevice(() async => throw StateError('no such app'));

      expect(await run(device), 1);

      expect(err.toString(), contains('launching the app failed'));
      expect(err.toString(), contains('no such app'));
    },
  );

  test('an app that announces no VM service fails the run, since the suite is '
      'driven through it', () async {
    final device = _FakeDevice(() async => AppInstance(process: FakeProcess()));

    expect(await run(device), 1);

    expect(err.toString(), contains('did not announce a VM service'));
  });

  test('an app that ends before registering the suite fails the run with the '
      'device\'s account of how it ended, and is stopped', () async {
    app.isolates['isolates/1'] = {};
    final instance = appRunning();
    final device = _FakeDevice(() async => instance)
      ..exitedBecause = 'The fake app exited with code 3 after announcing.';

    final result = run(device);
    await app.answeredGetVm.future;
    await app.vanish();

    expect(await result, 1);
    expect(err.toString(), contains('before it registered'));
    expect(err.toString(), contains('exited with code 3'));
    expect(device.stopped, [instance]);
  });

  test('a host that cannot give the device what it needs fails the run, '
      'saying what, before launching anything', () async {
    var launched = false;
    final device = _FakeDevice(() async {
      launched = true;
      return appRunning();
    });

    final result = await run(
      device,
      prepare: () async => throw StateError('the screen is locked'),
    );

    expect(result, 1);
    expect(err.toString(), contains('the screen is locked'));
    expect(launched, isFalse);
  });

  test('what the host gave the device is given back when the run ends, '
      'however it ends', () async {
    var given = false;
    final device = _FakeDevice(() async => throw StateError('launch failed'));

    await run(
      device,
      prepare: () async =>
          () async => given = true,
    );

    expect(given, isTrue);
  });

  test('a --test_filter that is not a regular expression is a usage error, '
      'not a run that selected nothing', () async {
    final device = _FakeDevice(() async => appRunning());

    final result = await run(
      device,
      environment: {'TESTBRIDGE_TEST_ONLY': '('},
    );

    expect(result, 64);
    expect(err.toString(), contains('not a regular expression'));
  });

  test(
    'a DART_TEST_TAGS that is not a tag selector is a usage error',
    () async {
      final device = _FakeDevice(() async => appRunning());

      final result = await run(
        device,
        environment: {'DART_TEST_TAGS': 'golden &&'},
      );

      expect(result, 64);
      expect(err.toString(), contains('DART_TEST_TAGS "golden &&"'));
      expect(err.toString(), contains('is not a tag selector'));
    },
  );

  test('an include_tags entry that is not a tag selector is a usage '
      'error', () async {
    final device = _FakeDevice(() async => appRunning());

    final result = await run(
      device,
      config: IntegrationRunnerConfig(
        source: '_main/pkg/app_test.dart',
        family: IntegrationFamily.desktop,
        appArtifacts: const ['_main/app.zip'],
        launcher: const {},
        testDisplayName: '//pkg:app_test',
        env: const {},
        includeTags: const ['a &&'],
      ),
    );

    expect(result, 64);
    expect(err.toString(), contains('include_tags entry "a &&"'));
  });

  test('annotations that cannot be read fail the run before the app is '
      'launched, naming the test', () async {
    var launched = false;
    final device = _FakeDevice(() async {
      launched = true;
      return appRunning();
    });

    final result = await run(
      device,
      source: "@Tags([1])\nlibrary;\nvoid main() {}\n",
    );

    expect(result, 1);
    expect(
      err.toString(),
      contains('cannot read the annotations of //pkg:app_test'),
    );
    expect(launched, isFalse);
  });

  test('a suite its @TestOn excludes passes with a note and the app is never '
      'launched', () async {
    var launched = false;
    final device = _FakeDevice(() async {
      launched = true;
      return appRunning();
    });

    final result = await run(
      device,
      source: "@TestOn('browser')\nlibrary;\nvoid main() {}\n",
    );

    expect(result, 0);
    expect(
      out.toString(),
      contains(
        'integration_test: //pkg:app_test is not run: '
        '@TestOn("browser") does not match the platform vm on ',
      ),
    );
    expect(launched, isFalse);
  });

  test('an app whose suite never registers fails at the ceiling, naming the '
      'extension it waited for', () async {
    // No isolate ever registers the extension: the wait is bounded by the
    // ceiling Bazel's own timeout gives, here the shortest it allows.
    app.isolates['isolates/1'] = {};
    final device = _FakeDevice(() async => appRunning());

    final result = await run(device, environment: {'TEST_TIMEOUT': '11'});

    expect(result, 1);
    expect(
      err.toString(),
      contains('did not register ext.flutter.integrationTest'),
    );
  }, timeout: const Timeout(Duration(seconds: 30)));

  group('the device of a web config', () {
    final webConfig = IntegrationRunnerConfig(
      source: '_main/pkg/app_test.dart',
      family: IntegrationFamily.web,
      appArtifacts: const ['_main/app_web'],
      launcher: const {'chrome': 'chrome+/chrome-headless-shell'},
      testDisplayName: '//pkg:web_test',
      env: const {},
    );

    test('is a headless Chrome, and the one the runner named, resolved from '
        'the runfiles', () async {
      final choice = await chooseDevice(
        webConfig,
        os: 'macos',
        resolve: (path) => '/runfiles/$path',
      );

      final device = choice.device as WebDevice;
      expect(device.webOptions!.browser.headless, isTrue);
      expect(
        (await device.requiredHostTools()).single.candidates,
        ['/runfiles/chrome+/chrome-headless-shell'],
      );
    });

    test('on macOS runs the browser without its own sandbox, which cannot be '
        'applied inside Bazel\'s', () async {
      final choice = await chooseDevice(
        webConfig,
        os: 'macos',
        resolve: (path) => '/runfiles/$path',
      );

      final device = choice.device as WebDevice;
      expect(device.webOptions!.browser.headless, isTrue);
      expect(device.webOptions!.browser.browserFlags, ['--no-sandbox']);
    });

    test('on Linux runs the browser with the runner\'s runtime and without '
        'its sandbox', () async {
      final linuxConfig = IntegrationRunnerConfig(
        source: '_main/pkg/app_test.dart',
        family: IntegrationFamily.web,
        appArtifacts: const ['_main/app_web'],
        launcher: const {
          'chrome': 'chrome+/chrome-headless-shell',
          'linuxRuntime': _linuxRuntime,
        },
        testDisplayName: '//pkg:web_test',
        env: const {},
      );
      final choice = await chooseDevice(
        linuxConfig,
        os: 'linux',
        resolve: (path) => '/runfiles/$path',
        environment: const {'DISPLAY': ':0', 'TEST_TMPDIR': '/tmp/t'},
      );

      final device = choice.device as WebDevice;
      expect(device.webOptions!.browser.headless, isTrue);
      expect(device.webOptions!.browser.browserFlags, ['--no-sandbox']);
    });

    test('on Linux is refused when the runner has no runtime, naming the '
        'attribute', () async {
      await expectLater(
        chooseDevice(webConfig, os: 'linux', resolve: (p) => p),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('linux_runtime'),
          ),
        ),
      );
    });

    test('a config that names no browser is refused, naming the key', () async {
      final unnamed = IntegrationRunnerConfig(
        source: '_main/pkg/app_test.dart',
        family: IntegrationFamily.web,
        appArtifacts: const ['_main/app_web'],
        launcher: const {},
        testDisplayName: '//pkg:web_test',
        env: const {},
      );

      await expectLater(
        chooseDevice(unnamed, os: 'macos', resolve: (p) => p),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('"launcher.chrome"'),
          ),
        ),
      );
    });
  });

  group('the device of a desktop config', () {
    test('is the Windows desktop on a Windows host, which takes nothing of the '
        'host beforehand', () async {
      final choice = await chooseDevice(
        _config,
        os: 'windows',
        resolve: (path) => path,
      );

      expect(choice.device, isA<WindowsDevice>());
      final give = await choice.prepare();
      await give();
    });

    test('is the macOS desktop on a macOS host', () async {
      final choice = await chooseDevice(
        _config,
        os: 'macos',
        resolve: (path) => path,
      );

      expect(choice.device, isA<MacOSDevice>());
    });

    test('is refused on a host with no runner, naming the hosts that have '
        'one', () async {
      await expectLater(
        chooseDevice(_config, os: 'fuchsia', resolve: (path) => path),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('macOS'),
              contains('Windows'),
              contains('Linux'),
              contains('fuchsia'),
            ),
          ),
        ),
      );
    });

    test('on Linux is an X server of the test\'s own, started when the host '
        'prepares and stopped when the run gives it back, which the app is '
        'shown on with the runtime\'s libraries', () async {
      final server = FakeProcess();
      final linuxConfig = IntegrationRunnerConfig(
        source: '_main/pkg/app_test.dart',
        family: IntegrationFamily.desktop,
        appArtifacts: const ['_main/app'],
        launcher: const {'linuxRuntime': _linuxRuntime},
        testDisplayName: '//pkg:linux_test',
        env: const {},
      );
      final choice = await chooseDevice(
        linuxConfig,
        os: 'linux',
        resolve: (path) => '/runfiles/$path',
        environment: const {'DISPLAY': ':0', 'TEST_TMPDIR': '/tmp/t'},
        startIsolated: (exe, args, env) async => server,
      );
      final device = choice.device as LinuxDevice;
      expect(device.environment, isNull, reason: 'no display before prepare');

      final preparing = choice.prepare();
      await server.outputAttached;
      server.emitStdout('5');
      final give = await preparing;

      expect(device.environment!['DISPLAY'], ':5');
      expect(
        device.environment!['LD_LIBRARY_PATH'],
        p.join('/runfiles/rt/root', 'usr', 'lib', 'x86_64-linux-gnu'),
      );
      expect(server.killed, isFalse);
      await give();
      expect(server.killed, isTrue);
    });

    test('on Linux is refused when the runner has no runtime, naming the '
        'attribute', () async {
      await expectLater(
        chooseDevice(_config, os: 'linux', resolve: (path) => path),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('linux_runtime'),
          ),
        ),
      );
    });
  });

  group('the device of an Android config', () {
    late Directory scratch;
    late String runfilesAdb;
    late String runfilesAapt2;
    setUp(() {
      scratch = Directory.systemTemp.createTempSync('android_choice_test');
      // The runner's `adb` and `aapt2`, as runfiles.
      runfilesAdb = p.join(scratch.path, 'runfiles', 'adb');
      runfilesAapt2 = p.join(scratch.path, 'runfiles', _aapt2);
      File(runfilesAdb).createSync(recursive: true);
      File(runfilesAapt2).createSync(recursive: true);
    });
    tearDown(() => scratch.deleteSync(recursive: true));

    final androidConfig = IntegrationRunnerConfig(
      source: '_main/pkg/app_test.dart',
      family: IntegrationFamily.android,
      appArtifacts: const ['_main/app.apk'],
      launcher: const {
        'aapt2': 'androidsdk/aapt2',
        'adb': 'androidsdk/platform-tools/adb',
      },
      testDisplayName: '//pkg:android_test',
      env: const {},
    );

    Future<DeviceChoice> choose({
      Map<String, String> environment = const {},
      required String devices,
      List<List<String>>? asked,
    }) => chooseDevice(
      androidConfig,
      os: 'macos',
      resolve: (path) => path.endsWith('aapt2') ? runfilesAapt2 : runfilesAdb,
      environment: environment,
      run: (executable, arguments) async {
        asked?.add([executable, ...arguments]);
        return ProcessResult(0, 0, devices, '');
      },
      lockDirectory: Directory(p.join(scratch.path, 'locks')),
    );

    const oneDevice = 'List of devices attached\n58051JEBF01271\tdevice\n';
    const twoDevices =
        'List of devices attached\n58051JEBF01271\tdevice\n'
        'emulator-5554\tdevice\n';

    test('is the attached device, driven with the adb and aapt2 the runner '
        'named, and expects the VM service a debug app serves', () async {
      final asked = <List<String>>[];

      final choice = await choose(devices: oneDevice, asked: asked);

      final device = choice.device as AndroidDevice;
      expect(device.deviceId, '58051JEBF01271');
      expect(device.adbPath, runfilesAdb);
      expect(device.aapt2Path, runfilesAapt2);
      expect(device.expectsVmService, isTrue);
      expect(asked, [
        [runfilesAdb, 'devices'],
      ]);
    });

    test('is the one ANDROID_SERIAL names when several are attached', () async {
      final choice = await choose(
        devices: twoDevices,
        environment: {'ANDROID_SERIAL': 'emulator-5554'},
      );

      expect((choice.device as AndroidDevice).deviceId, 'emulator-5554');
    });

    test('is refused when several are attached and none is named, naming '
        '`adb devices`', () async {
      await expectLater(
        choose(devices: twoDevices),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('`adb devices`'), contains('ANDROID_SERIAL')),
          ),
        ),
      );
    });

    test(
      'is refused when the runner\'s aapt2 is not there, naming the path',
      () async {
        File(runfilesAapt2).deleteSync();

        await expectLater(
          choose(devices: oneDevice),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('aapt2'), contains(runfilesAapt2)),
            ),
          ),
        );
      },
    );

    test(
      'is refused when the runner\'s adb is not there, naming the path',
      () async {
        File(runfilesAdb).deleteSync();

        await expectLater(
          choose(devices: oneDevice),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('adb'), contains(runfilesAdb)),
            ),
          ),
        );
      },
    );

    test('takes the lock on its serial for the run, so two tests do not '
        'install over each other', () async {
      final lockFile = File(
        p.join(scratch.path, 'locks', 'android-58051JEBF01271.lock'),
      );
      final choice = await choose(devices: oneDevice);
      expect(lockFile.existsSync(), isFalse, reason: 'taken when the run is');

      final give = await choice.prepare();

      expect(lockFile.existsSync(), isTrue);
      await give();
    });
  });

  group('the device of an iOS simulator config', () {
    final iosConfig = IntegrationRunnerConfig(
      source: '_main/pkg/app_test.dart',
      family: IntegrationFamily.iosSimulator,
      appArtifacts: const ['_main/app.ipa'],
      launcher: const {'deviceType': 'iPhone 16', 'runtime': ''},
      testDisplayName: '//pkg:ios_test',
      env: const {},
    );

    test('is a simulator that exists only once the host has prepared, made '
        'for this test and gone when the run gives it back', () async {
      final asked = <List<String>>[];
      final choice = await chooseDevice(
        iosConfig,
        os: 'macos',
        resolve: (path) => path,
        processId: 4242,
        run: (executable, arguments) async {
          if (executable == 'ps') {
            return ProcessResult(0, 0, 'Fri Nov  6 10:25:55 2026\n', '');
          }
          asked.add([executable, ...arguments]);
          return ProcessResult(
            0,
            0,
            switch (arguments[1]) {
              'create' => 'UDID-1\n',
              'list' => '{"devices":{}}',
              _ => '',
            },
            '',
          );
        },
      );
      final device = choice.device as TestSimulatorDevice;
      expect(asked, isEmpty, reason: 'nothing is made before the run is');
      expect(() => device.udid, throwsStateError);

      final give = await choice.prepare();

      final startedAt =
          DateTime(2026, 11, 6, 10, 25, 55).millisecondsSinceEpoch ~/ 1000;
      expect(device.udid, 'UDID-1');
      expect(asked, [
        ['xcrun', 'simctl', 'list', 'devices', '-j'],
        [
          'xcrun',
          'simctl',
          'create',
          'rules_flutter-pkg_ios_test-4242-$startedAt',
          'iPhone 16',
        ],
      ]);
      await give();
      expect(asked.skip(2).map((c) => c.skip(1).take(2).join(' ')), [
        'simctl shutdown',
        'simctl delete',
      ]);
    });

    test('is refused off macOS, which is where the simulators are', () async {
      await expectLater(
        chooseDevice(iosConfig, os: 'linux', resolve: (p) => p),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('macOS'), contains('linux')),
          ),
        ),
      );
    });

    test('a config that names no device type is refused, naming the key', () {
      final unnamed = IntegrationRunnerConfig(
        source: '_main/pkg/app_test.dart',
        family: IntegrationFamily.iosSimulator,
        appArtifacts: const ['_main/app.ipa'],
        launcher: const {'runtime': ''},
        testDisplayName: '//pkg:ios_test',
        env: const {},
      );

      expect(
        chooseDevice(unnamed, os: 'macos', resolve: (p) => p),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('"launcher.deviceType"'),
          ),
        ),
      );
    });
  });

  group('a run that is ended from outside', () {
    test('is stopped when Bazel terminates the test: the app is stopped and '
        'what the host gave is given back, so a timed-out run leaves nothing '
        'behind', () async {
      final launching = Completer<void>();
      final device = _FakeDevice(() {
        launching.complete();
        return Completer<AppInstance>().future;
      });
      var given = false;
      final terminate = StreamController<void>();

      final result = run(
        device,
        prepare: () async =>
            () async => given = true,
        terminated: terminate.stream,
      );
      await launching.future;
      terminate.add(null);

      expect(await result, 143);
      expect(given, isTrue);
      expect(device.abandoned, 1, reason: 'the launch in flight is undone');
      expect(err.toString(), contains('terminated while launching the app'));
    });

    test('says what the run was doing when it was terminated, which is all a '
        'timed-out run has to go on', () async {
      final preparing = Completer<void>();
      final terminate = StreamController<void>();

      final result = run(
        _FakeDevice(() async => appRunning()),
        prepare: () {
          preparing.complete();
          return Completer<Future<void> Function()>().future;
        },
        terminated: terminate.stream,
      );
      await preparing.future;
      terminate.add(null);

      expect(await result, 143);
      expect(
        err.toString(),
        matches(
          RegExp(
            r'terminated while preparing the device \(for 0s, \d+s into the '
            r'run\)',
          ),
        ),
      );
    });

    test(
      'is stopped once, though the run it interrupted finishes after',
      () async {
        final launched = Completer<AppInstance>();
        final started = Completer<void>();
        final device = _FakeDevice(() {
          started.complete();
          return launched.future;
        });
        var gave = 0;
        final terminate = StreamController<void>();

        final result = run(
          device,
          prepare: () async =>
              () async => gave++,
          terminated: terminate.stream,
        );
        await started.future;
        terminate.add(null);
        expect(await result, 143);

        launched.complete(appRunning());
        await pumpEventQueue();

        expect(gave, 1);
      },
    );
  });

  test('a host that cannot give back what it gave fails the run, saying '
      'what is left behind', () async {
    final device = _FakeDevice(() async => throw StateError('launch failed'));

    final result = await run(
      device,
      prepare: () async =>
          () async => throw StateError('the simulator X was not removed'),
    );

    expect(result, 1);
    expect(err.toString(), contains('the simulator X was not removed'));
  });

  test('a font request the test does not serve fails it, naming the path and '
      '`use_local_fonts = False`', () {
    final message = unservedFontsMessage([
      'fallback_fonts/notosans/v99/new.woff2',
    ]);

    expect(message, contains('fallback_fonts/notosans/v99/new.woff2'));
    expect(message, contains('`use_local_fonts = False`'));
    expect(message, contains('network'));
  });

  group('a web mount\'s directory', () {
    const spec = WebMount(
      directory: 'repo/fallback_fonts',
      file: 'repo/fallback_fonts/notosans/v42/a.woff2',
    );

    test('is where the file resolves to, less its path in the directory', () {
      // A runfiles tree resolves the file where the tree puts it, in the
      // host's separators.
      final root = Directory.systemTemp.createTempSync('mount');
      addTearDown(() => root.deleteSync(recursive: true));
      final font = File(p.joinAll([root.path, ...p.posix.split(spec.file)]))
        ..createSync(recursive: true);

      expect(
        mountDirectory('fallback_fonts', spec, (path) {
          expect(path, spec.file);
          return font.path;
        }),
        p.join(root.path, 'repo', 'fallback_fonts'),
      );
    });

    test('is found from a manifest that lists the file and not the '
        'directory', () {
      // With no runfiles tree the directory has no entry, the file has one,
      // and what it maps to is the file in the repository itself.
      final repository = Directory.systemTemp.createTempSync('repository');
      addTearDown(() => repository.deleteSync(recursive: true));
      final font = File(
        p.join(repository.path, 'fallback_fonts', 'notosans', 'v42', 'a.woff2'),
      )..createSync(recursive: true);
      String manifest(String path) => path == spec.file
          ? font.path
          : throw ArgumentError('$path is not in the manifest');

      expect(
        mountDirectory('fallback_fonts', spec, manifest),
        p.join(repository.path, 'fallback_fonts'),
      );
      expect(
        () => manifest(spec.directory),
        throwsArgumentError,
        reason: 'the directory itself does not resolve',
      );
    });

    test('fails naming the mount when the file does not resolve, or is '
        'not there', () {
      expect(
        () => mountDirectory(
          'fallback_fonts',
          spec,
          (_) => throw ArgumentError('no entry'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('fallback_fonts/'), contains('no entry')),
          ),
        ),
      );
      final empty = Directory.systemTemp.createTempSync('mount');
      addTearDown(() => empty.deleteSync(recursive: true));
      expect(
        () => mountDirectory(
          'fallback_fonts',
          spec,
          (_) => p.join(empty.path, 'no_such_dir', 'a.woff2'),
        ),
        throwsA(isA<StateError>()),
      );
    });
  });
}
