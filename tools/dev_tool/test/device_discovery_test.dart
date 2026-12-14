import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter_bazel_dev_tool/android_sdk.dart';
import 'package:flutter_bazel_dev_tool/device.dart';
import 'package:flutter_bazel_dev_tool/device_discovery.dart';
import 'package:test/test.dart';

/// An [AndroidSdk] that answers [tools].
class _FakeAndroidSdk extends AndroidSdk {
  final AndroidSdkTools? tools;

  const _FakeAndroidSdk(this.tools);

  @override
  Future<AndroidSdkTools?> find() async => tools;

  @override
  String get absence => 'this workspace has no Android SDK (fake).';
}

const _adbDevices =
    'List of devices attached\n'
    'emulator-5554          device product:sdk_gphone64_arm64 '
    'model:sdk_gphone64_arm64 device:emu64a transport_id:1\n'
    'R5CT000000   unauthorized usb:1-1 transport_id:2\n';

const _emulatorProps =
    '[ro.build.version.release]: [16]\n'
    '[ro.build.version.sdk]: [36]\n'
    '[ro.hardware]: [ranchu]\n'
    '[ro.product.cpu.abi]: [arm64-v8a]\n'
    '[ro.product.cpu.abilist]: [arm64-v8a]\n'
    '[ro.product.model]: [sdk_gphone64_arm64]\n';

void main() {
  group('parseSimctlDevices', () {
    test('every simulator, booted ones available, by -d id', () {
      final devices = parseSimctlDevices(
        json.encode({
          'devices': {
            'com.apple.CoreSimulator.SimRuntime.iOS-27-2': [
              {'udid': 'BOOTED', 'name': 'iPhone 17', 'state': 'Booted'},
              {'udid': 'OFF', 'name': 'iPad', 'state': 'Shutdown'},
            ],
          },
        }),
      );
      expect(
        [for (final d in devices) d.id],
        [
          'ios-simulator:BOOTED',
          'ios-simulator:OFF',
        ],
      );
      expect([for (final d in devices) d.available], [true, false]);
      expect(devices.first.row, [
        'iPhone 17 (mobile)',
        'ios-simulator:BOOTED',
        'ios',
        // An Intel Mac's simulator is one rules_flutter does not build for.
        _arm64Mac
            ? 'com.apple.CoreSimulator.SimRuntime.iOS-27-2 (simulator)'
            : 'com.apple.CoreSimulator.SimRuntime.iOS-27-2 (unsupported) '
                  '(simulator)',
      ]);
      expect(devices.last.description, "the iOS simulator 'iPad' (Shutdown)");
    });
  });

  group('Android', () {
    test('parses adb devices -l in any state', () {
      expect(parseAdbDevices(_adbDevices), [
        (serial: 'emulator-5554', state: 'device', model: 'sdk_gphone64_arm64'),
        (serial: 'R5CT000000', state: 'unauthorized', model: null),
      ]);
    });

    test('an emulator, described by its properties as upstream does', () {
      final device = androidDeviceFrom(
        parseAdbDevices(_adbDevices).first,
        parseAdbProperties(_emulatorProps),
      );
      expect(device.row, [
        'sdk gphone64 arm64 (mobile)',
        'android:emulator-5554',
        'android-arm64',
        'Android 16 (API 36) (emulator)',
      ]);
      expect(device.toJson(), {
        'name': 'sdk gphone64 arm64',
        'id': 'android:emulator-5554',
        'isSupported': true,
        'targetPlatform': 'android-arm64',
        'emulator': true,
        'sdk': 'Android 16 (API 36)',
        'capabilities': {
          'hotReload': true,
          'hotRestart': true,
          'screenshot': true,
          'flutterExit': true,
          'hardwareRendering': true,
          'startPaused': true,
        },
      });
    });

    test('an ABI rules_flutter does not build for is unsupported', () {
      final device = androidDeviceFrom(
        (serial: 'X', state: 'device', model: 'old'),
        {'ro.product.cpu.abi': 'x86', 'ro.product.cpu.abilist': 'x86'},
      );
      expect(device.supported, isFalse);
      expect(device.targetPlatform, 'android-x86');
    });

    test('a device paired over Wi-Fi is wireless', () {
      final device = androidDeviceFrom((
        serial: 'adb-R5CT-abc._adb-tls-connect._tcp',
        state: 'device',
        model: null,
      ), const {});
      expect(device.connection, DeviceConnection.wireless);
    });
  });

  test('an iOS device by its UDID, wireless over the network', () {
    final device = iosDeviceFrom(
      IOSDeviceInfo(
        udid: '00008101-001C',
        coreDeviceId: 'CORE',
        name: "Aran's iPhone",
        transport: IOSDeviceTransport.wireless,
        hostnames: const [],
        osVersion: '27.2 24B119',
      ),
    );
    expect(device.row, [
      "Aran's iPhone (mobile)",
      'ios:00008101-001C',
      'ios',
      'iOS 27.2 24B119',
    ]);
    expect(device.answersTo, {'00008101-001C', 'CORE'});
    expect(device.connection, DeviceConnection.wireless);
  });

  group('DeviceDiscovery.lookUp', () {
    test('asks adb each ready device\'s properties, in one call', () async {
      final calls = <String>[];
      Future<ProcessResult> run(String exe, List<String> args) async {
        calls.add([exe, ...args].join(' '));
        return ProcessResult(
          0,
          0,
          args.contains('getprop') ? _emulatorProps : _adbDevices,
          '',
        );
      }

      final lookup = await DeviceDiscovery(
        androidSdk: const _FakeAndroidSdk(
          AndroidSdkTools(adb: '/adb', aapt2: '/aapt2'),
        ),
        run: run,
        appleHost: false,
      ).lookUp();
      expect(calls, [
        '/adb devices -l',
        '/adb -s emulator-5554 shell getprop',
      ]);
      expect(
        [for (final d in lookup.devices) (d.id, d.available)],
        [
          ('android:emulator-5554', true),
          ('android:R5CT000000', false),
        ],
      );
      expect(lookup.answered, ['adb']);
    });

    test('a lookup that does not answer is named, with why', () async {
      final lookup = await DeviceDiscovery(
        androidSdk: const _FakeAndroidSdk(null),
        run: (exe, args) async =>
            throw StateError('`xcrun` did not answer within 1000ms'),
        appleHost: true,
      ).lookUp();
      expect(lookup.devices, isEmpty);
      expect(lookup.unanswered.keys, ['simctl', 'devicectl']);
      expect(lookup.unanswered['simctl'], contains('did not answer'));
      expect(lookup.androidAbsence, contains('no Android SDK'));
    });
    test(
      'a lookup on a Mac without Xcode selected says how to select it',
      () async {
        final lookup = await DeviceDiscovery(
          androidSdk: const _FakeAndroidSdk(null),
          run: (exe, args) async => ProcessResult(
            0,
            72,
            '',
            'xcrun: error: unable to find utility "${args.first}", not a '
                'developer tool or in PATH',
          ),
          appleHost: true,
        ).lookUp();
        expect(lookup.unanswered.keys, ['simctl', 'devicectl']);
        expect(lookup.unanswered['simctl'], contains('finds no `simctl`'));
        expect(
          lookup.unanswered['devicectl'],
          contains('finds no `devicectl`'),
        );
        expect(lookup.unanswered['simctl'], contains('xcode-select --switch'));
      },
    );
  });

  group('Chrome', () {
    Future<(String, List<String>)> chromeOf(
      String executable,
      Map<String, ProcessResult> answers, {
      bool windowsHost = false,
    }) async {
      final calls = <String>[];
      final host = await DeviceDiscovery(
        androidSdk: const _FakeAndroidSdk(null),
        run: (exe, args) async {
          final call = [exe, ...args].join(' ');
          calls.add(call);
          return answers[call] ?? ProcessResult(0, 1, '', '');
        },
        appleHost: false,
        windowsHost: windowsHost,
      ).hostDevices(chrome: executable);
      final chrome = host.singleWhere((d) => d.kind == 'chrome');
      return (
        chrome.sdk,
        [
          for (final c in calls)
            if (!c.startsWith('sw_vers')) c,
        ],
      );
    }

    test('in an app bundle, its version is read from Info.plist, '
        'never by starting it', () async {
      const exe =
          '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
      final (version, calls) = await chromeOf(exe, {
        'plutil -convert json -o - '
                '/Applications/Google Chrome.app/Contents/Info.plist':
            ProcessResult(
              0,
              0,
              jsonEncode({
                'CFBundleExecutable': 'Google Chrome',
                'CFBundleShortVersionString': '157.0.8103.80',
              }),
              '',
            ),
      });
      expect(version, 'Google Chrome 157.0.8103.80');
      expect(calls, everyElement(isNot(startsWith(exe))));
    });

    test('on Windows, its version is the registry\'s', () async {
      final (version, calls) = await chromeOf(
        r'C:\Program Files\Google\Chrome\Application\chrome.exe',
        {
          r'reg query HKEY_CURRENT_USER\Software\Google\Chrome\BLBeacon '
              '/v version': ProcessResult(
            0,
            0,
            '\r\nHKEY_CURRENT_USER\\Software\\Google\\Chrome\\BLBeacon\r\n'
                '    version    REG_SZ    157.0.8103.80\r\n\r\n',
            '',
          ),
        },
        windowsHost: true,
      );
      expect(version, 'Google Chrome 157.0.8103.80');
      expect(calls, everyElement(isNot(contains('chrome.exe'))));
    });

    test('on Windows, another browser\'s version is not Chrome\'s', () async {
      final (edge, edgeCalls) = await chromeOf(
        r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
        {
          r'reg query HKEY_CURRENT_USER\Software\Microsoft\Edge\BLBeacon '
              '/v version': ProcessResult(
            0,
            0,
            '    version    REG_SZ    150.0.1\r\n',
            '',
          ),
        },
        windowsHost: true,
      );
      expect(edge, 'Microsoft Edge 150.0.1');
      expect(edgeCalls, everyElement(isNot(contains('Google'))));

      final (other, otherCalls) = await chromeOf(
        r'C:\Tools\chromium\chrome-win\thorium.exe',
        {},
        windowsHost: true,
      );
      expect(other, 'unknown');
      expect(otherCalls, isEmpty);
    });

    test('outside an app bundle on Linux, it says with --version', () async {
      final (version, calls) = await chromeOf('/usr/bin/google-chrome', {
        '/usr/bin/google-chrome --version': ProcessResult(
          0,
          0,
          'Google Chrome 157.0.8103.80 \n',
          '',
        ),
      });
      expect(version, 'Google Chrome 157.0.8103.80');
      expect(calls, ['/usr/bin/google-chrome --version']);
    });

    test('is listed when its version cannot be read', () async {
      final (version, _) = await chromeOf(
        '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
        {},
      );
      expect(version, 'unknown');
    });
  });
}

final _arm64Mac = Abi.current() == Abi.macosArm64;
