/// Verifies the Windows bundle produced by flutter_windows_app has the expected
/// directory structure, and that its executable carries the icon, version
/// information and manifest of the `flutter create` runner.
///
/// Runs as a Bazel dart_test with the bundle as data dependency. Its args are
/// the `$(rlocationpath)`s of the bundle and of the runner's `app_icon.ico`.
library;

import 'package:rules_flutter_e2e_testing/desktop_bundle.dart';
import 'package:rules_flutter_e2e_testing/runfiles_paths.dart';

void main(List<String> args) {
  WindowsBundle.fromRunfiles(args[0])
    ..checkStandardLayout()
    ..checkRunnerResources(
      version: '2.3.4+56',
      fileVersion: [2, 3, 4, 56],
      icon: requireRunfile(args[1]),
    )
    ..finish();
}
