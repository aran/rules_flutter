/// Verifies the Linux bundle produced by flutter_linux_app has the expected
/// directory structure.
///
/// Runs as a Bazel dart_test with the bundle as data dependency. Its one arg is
/// the bundle's `$(rlocationpath)`.
library;

import 'package:rules_flutter_e2e_testing/desktop_bundle.dart';

void main(List<String> args) {
  LinuxBundle.fromRunfiles(args.single)
    ..checkStandardLayout()
    ..finish();
}
