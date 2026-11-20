/// Runtime verification of Flutter profile mode: launches the profile-built
/// macOS .app and checks what a profile engine serves.
///
/// Requires a GUI session, so it is `manual`. Run explicitly:
/// `bazel test :verify_macos_profile_app_test --test_tag_filters=`
///
/// The app comes from `:app_profile`, which builds `:app` with
/// `-c opt --@rules_flutter//flutter:profile` whatever the command line says.
///
/// Like `verify_macos_app_test`, everything is addressed by the PID this test
/// launched, by running `Contents/MacOS/<exe>` directly.
///
/// Pass criteria:
/// - The app prints its Dart VM service URI (a release build prints none).
/// - The isolate's `extensionRPCs` include `ext.flutter.profileWidgetBuilds`
///   and exclude the debug-only `ext.flutter.reassemble`.
/// - Once a frame has rendered, `getVMTimeline` returns trace events.
library;

// This script's diagnostics are its product: it reports what it found in
// the built artifact to the bazel test log, so `print` is its output
// channel rather than a stray debugging statement.
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:rules_flutter_e2e_testing/app_process.dart';
import 'package:rules_flutter_e2e_testing/macos_bundle.dart';

const _overall = Duration(seconds: 60);
const _profileExtension = 'ext.flutter.profileWidgetBuilds';
const _debugOnlyExtension = 'ext.flutter.reassemble';

final _serviceLine = RegExp(
  r'The Dart VM service is listening on (http://\S+)',
);

Future<void> main(List<String> args) async {
  final bundle = MacosBundle.fromRunfiles(
    args.single,
    appName: 'Flutter App',
    prefix: 'macos_profile_app_test',
  );
  AppProcess? app;
  final client = HttpClient();
  try {
    final launched = app = await AppProcess.start(bundle.runner);
    final deadline = DateTime.now().add(_overall);

    Never fail(String message) {
      stderr.writeln('FAIL: $message');
      launched.dumpOutput();
      exit(1);
    }

    // A crash ends the wait at once rather than after the timeout.
    final line = await launched.waitForLine(_serviceLine, timeout: _overall);
    if (line == null) {
      fail(
        'the app printed no "The Dart VM service is listening on" line '
        '(exit code: ${launched.exitCode ?? 'still running'}); a profile '
        'build must serve a VM service',
      );
    }
    final uri = Uri.parse(_serviceLine.firstMatch(line)!.group(1)!);
    print('VM service: $uri');

    Future<Map<String, dynamic>> call(
      String method, [
      Map<String, String> params = const {},
    ]) async {
      final result = await _call(client, uri, method, params, deadline);
      if (result == null) fail('$method got no answer from the VM service');
      return result;
    }

    final vm = await call('getVM');
    final isolates = (vm['isolates'] as List?) ?? const [];
    if (isolates.isEmpty) fail('getVM listed no isolates');
    final isolateId = (isolates.first as Map)['id'] as String;

    // The service is up before the framework registers its extensions, so ask
    // until the profile one appears, the app dies, or the deadline passes.
    var extensions = <String>[];
    while (!extensions.contains(_profileExtension) &&
        !extensions.contains(_debugOnlyExtension)) {
      if (launched.exited) {
        fail(
          'the app exited with code ${launched.exitCode} before registering '
          'extensions',
        );
      }
      if (DateTime.now().isAfter(deadline)) {
        fail(
          'extensionRPCs lacks $_profileExtension after '
          '${_overall.inSeconds}s: the app is not a profile build. '
          'Found: $extensions',
        );
      }
      final isolate = await call('getIsolate', {'isolateId': isolateId});
      extensions = ((isolate['extensionRPCs'] as List?) ?? const [])
          .cast<String>();
    }
    print('Isolate $isolateId has ${extensions.length} extension RPCs.');
    print('Has $_profileExtension: ${extensions.contains(_profileExtension)}');
    print(
      'Has $_debugOnlyExtension: ${extensions.contains(_debugOnlyExtension)}',
    );
    if (extensions.contains(_debugOnlyExtension)) {
      fail(
        'extensionRPCs contains the debug-only $_debugOnlyExtension: the '
        'app is a debug build',
      );
    }

    // The timeline fills once the engine draws, so ask until it has an event,
    // the app dies, or the overall deadline passes.
    var events = 0;
    while (events == 0) {
      if (launched.exited) {
        fail(
          'the app exited with code ${launched.exitCode} before the timeline '
          'had any event',
        );
      }
      final timeline = await call('getVMTimeline');
      events = ((timeline['traceEvents'] as List?) ?? const []).length;
    }
    print('Timeline traceEvents: $events');
    print('PASS');
  } finally {
    client.close(force: true);
    await app?.stop();
    bundle.dispose();
  }
}

/// Calls the VM service's HTTP endpoint [method] and returns its `result`, or
/// null if [deadline] passes first.
///
/// The service can trail the printed URI slightly, and the timeline can be
/// empty at first, so a refused connection or an error reply is asked again
/// until the deadline. Each retry waits on a socket round trip, not a sleep.
Future<Map<String, dynamic>?> _call(
  HttpClient client,
  Uri base,
  String method,
  Map<String, String> params,
  DateTime deadline,
) async {
  final url = base.replace(
    path: '${base.path}$method',
    queryParameters: params.isEmpty ? null : params,
  );
  while (DateTime.now().isBefore(deadline)) {
    try {
      final request = await client.getUrl(url);
      final response = await request.close();
      final json =
          jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>;
      final result = json['result'];
      if (result is Map<String, dynamic>) return result;
    } on SocketException {
      // Not accepting connections yet; ask again.
    }
  }
  return null;
}
