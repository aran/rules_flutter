/// Copies a file a build action or a run was handed as an input.
///
/// With symlinks enabled on Windows (`--windows_enable_symlinks` and Developer
/// Mode), Bazel hands an action its inputs as symlinks and junctions. Dart's
/// `File.copySync` there refuses a source that is a link and reports "file not
/// found", where macOS and Linux follow the link. So a file that may be an
/// input is copied by what it resolves to.
///
/// Plain `dart:io` and nothing else: the rule tools that import this run with
/// the bare Dart SDK, and the dev tool imports it as
/// `package:flutter_rule_tools/copy_input.dart`.
library;

import 'dart:io';

/// Copies the file [from] to [to], replacing a file already there.
///
/// [from] may be a symlink, or inside a directory that is one; the copy is of
/// the file it resolves to.
void copyInput(String from, String to) {
  File(File(from).resolveSymbolicLinksSync()).copySync(to);
}
