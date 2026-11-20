/// Verifies the Linux bundle has the expected structure,
/// including the native shared library with the correct filename. The test's
/// one arg is the bundle's `$(rlocationpath)`.
library;

import 'package:rules_flutter_e2e_testing/desktop_bundle.dart';

void main(List<String> args) {
  final bundle = LinuxBundle.fromRunfiles(args.single);
  bundle
    ..checkStandardLayout()
    ..check.exists(
      'Native lib libmultiply.so',
      bundle.lib('libmultiply.so'),
      nonEmpty: true,
    )
    ..finish();
}
