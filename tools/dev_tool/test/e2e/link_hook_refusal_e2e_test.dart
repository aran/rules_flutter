/// A link hook that refuses the program fails the application's build.
///
/// `//package_assets:dynamic_app` builds a `Glyph` at run time, which the link
/// hook of its package `glyphs` cannot name when linking. The hook's own words
/// must reach the user, from the native build and the web one alike. The
/// targets are tagged `manual`, so only this test builds them.
@Tags(['e2e'])
library;

import 'dart:io';

import 'package:test/test.dart';

import 'dev_tool_e2e_harness.dart';

/// The apps under test.
const _app = E2eApp('packages', 'package_assets');

void main() {
  for (final target in ['dynamic_app', 'dynamic_web']) {
    test(
      '$target does not build, and says why in the hook\'s words',
      () async {
        final build = await Process.run('bazel', [
          'build',
          _app.label(target),
          '--noshow_progress',
          '--curses=no',
          '--color=no',
        ], workingDirectory: _app.moduleRoot);
        expect(build.exitCode, isNot(0));
        expect(
          '${build.stderr}',
          allOf(
            contains('hook/link.dart of package `glyphs` exited with code 1'),
            contains('a Glyph is constructed at run time'),
          ),
        );
      },
      timeout: const Timeout(Duration(minutes: 10)),
    );
  }
}
