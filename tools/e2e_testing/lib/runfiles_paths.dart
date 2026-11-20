/// Where a test finds the artifact it inspects.
library;

import 'dart:io';

import 'package:runfiles/runfiles.dart';

/// The path of [rlocationPath] in the test's runfiles, resolved through
/// `package:runfiles` so it also works where runfiles are a manifest and not a
/// tree (Windows CI).
///
/// [rlocationPath] is what `$(rlocationpath :target)` expands to in the test
/// target's `args` (`_main/pkg/app.zip`), which the test reads from its
/// `main(List<String> args)`; the BUILD file, not the Dart source, names the
/// file.
///
/// Exits 1 if nothing is there.
String requireRunfile(String rlocationPath, {String what = 'File'}) {
  final path = Runfiles.create().rlocation(rlocationPath);
  if (!FileSystemEntity.isDirectorySync(path) && !File(path).existsSync()) {
    stderr.writeln('$what not found at $path');
    exit(1);
  }
  return path;
}

/// The one of [rlocationPaths] (the `$(rlocationpaths :target)` expansions a
/// test is given) that ends in [suffix], for a target with no output group or
/// `filegroup` naming that file alone. Exits 1 unless exactly one does.
String pickRlocationPath(Iterable<String> rlocationPaths, String suffix) {
  final matches = rlocationPaths.where((p) => p.endsWith(suffix)).toList();
  if (matches.length != 1) {
    stderr.writeln(
      'Expected one runfile ending in $suffix among '
      '${rlocationPaths.toList()}, found ${matches.length}',
    );
    exit(1);
  }
  return matches.single;
}
