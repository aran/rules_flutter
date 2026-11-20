/// Running the `bazel run` program of an add-to-app target from a test.
library;

import 'dart:io';

import 'runfiles_paths.dart';

/// Runs the `bazel run` program of a `flutter_ios_xcframeworks` or
/// `flutter_macos_xcframeworks` target, as `bazel run //:<name> -- --output=<dir>`
/// would, into [output] (or a new directory in the system temp), and returns
/// that directory.
///
/// [layout] is the `$(rlocationpath :<name>)` of the target. Its program and
/// config are the files beside it that the rule names `<name>.export` and
/// `<name>.xcframeworks_export.json`. The target's runfiles must be the test's.
/// Exits 1 if the program fails.
String exportXcframeworks(String layout, {String? output}) {
  final program = requireRunfile(
    '$layout.export',
    what: 'The export program',
  );
  final destination =
      output ?? Directory.systemTemp.createTempSync('add_to_app_export').path;
  final result = Process.runSync(
    program,
    ['--output=$destination'],
    environment: {
      'RULES_FLUTTER_XCFRAMEWORKS_CONFIG': '$layout.xcframeworks_export.json',
      'BUILD_WORKSPACE_DIRECTORY': destination,
      'BUILD_WORKING_DIRECTORY': destination,
    },
  );
  if (result.exitCode != 0) {
    stderr.writeln(
      'The export program $program failed:\n${result.stdout}${result.stderr}',
    );
    exit(1);
  }
  return destination;
}
