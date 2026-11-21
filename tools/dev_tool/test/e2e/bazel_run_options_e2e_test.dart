/// End-to-end: an option given to `bazel run` before the `--` reaches the
/// tool's build of the app, or the tool refuses, naming it and its
/// `--build-arg`.
///
/// Those options configure the build of flutter_bazel itself; the tool builds
/// the app with a bazel command of its own. The workspace gets a
/// `string_flag` and a target that writes the flag's value to a file, so the
/// test reads what the tool's build actually got.
@Tags(['e2e'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'dev_tool_e2e_harness.dart';
import 'editable_workspace.dart';

const _defs = '''
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")

def _probe_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".txt")
    ctx.actions.write(out, ctx.attr.flavor[BuildSettingInfo].value + "\\n")
    return [DefaultInfo(files = depset([out]))]

probe = rule(implementation = _probe_impl, attrs = {"flavor": attr.label()})
''';

const _build = '''
load("@bazel_skylib//rules:common_settings.bzl", "string_flag")
load(":defs.bzl", "probe")

string_flag(
    name = "flavor",
    build_setting_default = "free",
)

probe(
    name = "probe",
    flavor = ":flavor",
)
''';

/// How long one `bazel run` may take. The workspace copy has an output base
/// of its own, so the first one builds flutter_bazel there, from the shared
/// disk cache at best.
const _deadline = Duration(minutes: 30);

/// `bazel run <before> @rules_flutter//tools/dev_tool:flutter_bazel -- build
/// -t //reach:probe <after>` in [root]: its exit code, null when it was still
/// running at [_deadline], and everything it printed until then.
Future<({int? exitCode, String output})> _bazelRun(
  String root, {
  List<String> before = const [],
  List<String> after = const [],
}) async {
  final process = await Process.start('bazel', [
    'run',
    '--noshow_progress',
    '--curses=no',
    '--color=no',
    ...before,
    '@rules_flutter//tools/dev_tool:flutter_bazel',
    '--',
    'build',
    '-t',
    '//reach:probe',
    ...after,
  ], workingDirectory: root);
  final output = StringBuffer();
  final read = [
    for (final stream in [process.stdout, process.stderr])
      stream.transform(utf8.decoder).forEach(output.write),
  ];
  int? exitCode;
  try {
    exitCode = await process.exitCode.timeout(_deadline);
    await Future.wait(read);
  } on TimeoutException {
    process.kill();
  }
  return (exitCode: exitCode, output: output.toString());
}

void main() {
  late EditableWorkspace ws;
  late File probe;

  setUpAll(() async {
    ws = await editableWorkspace(const E2eApp('smoke'));
    ws.dir('reach').createSync();
    ws.file('reach/defs.bzl').writeAsStringSync(_defs);
    ws.file('reach/BUILD.bazel').writeAsStringSync(_build);
    probe = File(p.join(ws.root, 'bazel-bin', 'reach', 'probe.txt'));
  });

  test(
    'a flag given to `bazel run` alone is refused, by name',
    () async {
      final result = await _bazelRun(
        ws.root,
        before: ['--//reach:flavor=paid'],
      );
      final output = result.output;
      expect(result.exitCode, isNotNull, reason: output);
      expect(result.exitCode, isNot(0), reason: output);
      expect(
        output,
        contains(
          '--//reach:flavor: `bazel run` set paid, the app build would get '
          'its default',
        ),
      );
      expect(output, contains('--build-arg=--//reach:flavor=paid'));
      expect(
        probe.existsSync(),
        isFalse,
        reason: 'refused before anything was built',
      );
    },
    timeout: const Timeout(Duration(minutes: 35)),
  );

  test(
    'the --build-arg route reaches the build',
    () async {
      final result = await _bazelRun(
        ws.root,
        after: ['--build-arg=--//reach:flavor=paid'],
      );
      expect(
        result.exitCode,
        0,
        reason: result.output,
      );
      expect(probe.readAsStringSync().trim(), 'paid');
    },
    timeout: const Timeout(Duration(minutes: 35)),
  );

  test(
    'a flag given both ways is not refused',
    () async {
      final result = await _bazelRun(
        ws.root,
        before: ['--//reach:flavor=paid'],
        after: ['--build-arg=--//reach:flavor=paid'],
      );
      expect(
        result.exitCode,
        0,
        reason: result.output,
      );
      expect(probe.readAsStringSync().trim(), 'paid');
    },
    timeout: const Timeout(Duration(minutes: 35)),
  );
}
