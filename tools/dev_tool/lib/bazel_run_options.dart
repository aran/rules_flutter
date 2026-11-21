/// The options `bazel run` built flutter_bazel with, and whether they reach the
/// builds the tool runs itself.
///
/// `bazel run --//:flavor=paid @rules_flutter//tools/dev_tool:flutter_bazel --
/// run -t //:app` reads as building the app with `--//:flavor=paid`. It does
/// not: the options before `--` configure the build of flutter_bazel, and the
/// tool builds the app with a `bazel build` of its own, which takes only the
/// flutter_bazel flags (`--config`, `--build-arg`, …). Bazel hands the program
/// it runs no record of its options, so without this the app would build
/// without them, silently.
///
/// The Bazel server still holds the configurations of the last command it
/// analysed, which right after `bazel run` are the run's, and `bazel config`
/// prints their options. Each set of options makes one top-level configuration.
/// Three are compared, option by option:
///
///  * the run's, read before anything else analyses;
///  * a baseline, the configuration of a `bazel build` given no options at
///    all, so only the `.bazelrc` files (and any wrapper) set it;
///  * the configuration of the tool's own build, from the options it will
///    build with.
///
/// What the run has and the baseline lacks is what `bazel run` was given. Each
/// such option has to have the same value in the tool's build, or the command
/// is refused, naming the option and how to pass it to the tool instead. The
/// tool's own options (`-c dbg`, a device's `--platforms`, …) never show up as
/// given to `bazel run`, since the baseline has them as the run does.
///
/// The configurations are the server's state, which any other client of the
/// server can replace between `bazel run` and this read. Every Bazel command
/// that analyses writes a profile to the output base, named by its invocation
/// id, and points `command.profile.gz` at the newest one, so after each read
/// the newest profile has to be the command the read is about: `bazel run`'s,
/// whose id `bazel run` hands the program as `BUILD_ID`, or a baseline or
/// tool build started here with an `--invocation_id` of its own. When it is
/// not, the options cannot be told, and the command is refused rather than
/// guessed at.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'dev_tool_exception.dart';

/// How the check reaches bazel: `Bazel.run`.
typedef BazelRunOptionsRunner = Future<ProcessResult> Function(
  List<String> args, {
  required String workingDirectory,
});

/// A top-level configuration's options, by the name a command line gives
/// them: a native option's name (`compilation_mode`, `copt`), or a Starlark
/// flag's label as Bazel prints it (`//:flavor`, `@@rules_dart+//dart:x`).
///
/// A Starlark flag at its default value is absent, as Bazel leaves it out.
typedef ConfigurationOptions = Map<String, String>;

/// The CoreOptions entry that names the Starlark transitions a configuration
/// came through; `[]` for a configuration made from a command's options.
const _transitionedBy = 'affected by starlark transition';

/// The fragment a test-trimmed configuration lacks
/// (`--trim_test_configuration`). The untrimmed configuration is the one a
/// command's options make; Bazel derives the trimmed one from it.
const _testOptionsSuffix = r'TestConfiguration$TestOptions';

const _coreOptions =
    'com.google.devtools.build.lib.analysis.config.CoreOptions';

/// The top-level configuration in [dump], the output of `bazel config
/// --dump_all --output=json`: the one configuration that is not for the
/// execution platform, not test-trimmed, and reached through no transition.
///
/// Returns null when the server holds no such configuration, or more than
/// one, so that which is the command's cannot be told. [why] then says which.
ConfigurationOptions? topLevelConfiguration(
  String dump, {
  void Function(String why)? why,
}) {
  final configurations = jsonDecode(dump) as List;
  final candidates = <ConfigurationOptions>[];
  for (final configuration in configurations.cast<Map<String, Object?>>()) {
    if (configuration['isExec'] == true) continue;
    final fragments = [
      for (final fragment
          in (configuration['fragmentOptions'] as List? ?? const []))
        fragment as Map<String, Object?>,
    ];
    if (!fragments.any(
      (f) => (f['name'] as String).endsWith(_testOptionsSuffix),
    )) {
      continue;
    }
    final core = fragments.firstWhere(
      (f) => f['name'] == _coreOptions,
      orElse: () => const {},
    );
    final transitions = (core['options'] as Map?)?[_transitionedBy];
    if (transitions != '[]') continue;
    candidates.add({
      for (final fragment in fragments)
        for (final MapEntry(:key, :value)
            in ((fragment['options'] as Map?) ?? const {}).entries)
          // Entries whose names have spaces are Bazel's own bookkeeping
          // (`affected by starlark transition`), not options.
          if (!(key as String).contains(' ')) key: value as String,
    });
  }
  if (candidates.length == 1) return candidates.single;
  why?.call(
    candidates.isEmpty
        ? 'the Bazel server holds no configuration a command\'s own options '
              'made'
        : 'the Bazel server holds ${candidates.length} configurations a '
              'command\'s own options made, so which is the one asked about '
              'cannot be told',
  );
  return null;
}

/// Options of a `bazel run` that are about running the program, not about
/// building it, and so are not expected to reach any build.
const _runOnlyOptions = {'run_under'};

/// The options [run] sets that [baseline] does not, with the value [run] gives
/// each: what `bazel run` was given beyond what every build here gets. A null
/// value is a Starlark flag that the run returned to its default.
Map<String, String?> optionsGivenToRun({
  required ConfigurationOptions run,
  required ConfigurationOptions baseline,
}) => {
  for (final name in {...run.keys, ...baseline.keys})
    if (!_runOnlyOptions.contains(name) && run[name] != baseline[name])
      name: run[name],
};

/// An option `bazel run` was given that the tool's build would not get.
class UnmetRunOption {
  /// The option's name: a native option's name or a Starlark flag's label.
  final String name;

  /// What `bazel run` set it to; null for a Starlark flag at its default.
  final String? run;

  /// What the tool's build would get; null for a Starlark flag at its default.
  final String? build;

  const UnmetRunOption({
    required this.name,
    required this.run,
    required this.build,
  });

  /// The option as a command line spells it, with [value].
  String flag(String value) => '--$name=$value';

  /// The values a command line gives the option to make it [run]: one for a
  /// single-valued option, one per value for a list Bazel accumulates. Bazel
  /// prints a list as `[a, b]`, and only the values the build lacks are
  /// needed.
  List<String> get runValues {
    final value = run;
    if (value == null) return const ['<its default>'];
    List<String>? items(String? printed) =>
        printed != null && printed.startsWith('[') && printed.endsWith(']')
        ? [
            for (final item
                in printed.substring(1, printed.length - 1).split(', '))
              if (item.isNotEmpty) item,
          ]
        : null;
    final runItems = items(value);
    if (runItems == null) return [value];
    final buildItems = items(build) ?? const [];
    return [
      for (final item in runItems)
        if (!buildItems.contains(item)) item,
    ];
  }
}

/// The options of [given] whose value [build] does not have.
List<UnmetRunOption> unmetRunOptions({
  required Map<String, String?> given,
  required ConfigurationOptions build,
}) => [
  for (final MapEntry(key: name, value: run) in given.entries)
    if (build[name] != run)
      UnmetRunOption(name: name, run: run, build: build[name]),
]..sort((a, b) => a.name.compareTo(b.name));

/// The refusal for [unmet], with how to pass each option to the tool.
///
/// [compilationModeFlag] is whether the command has a `-c` of its own, which
/// is how it takes a compilation mode rather than through `--build-arg`.
String unmetRunOptionsMessage(
  List<UnmetRunOption> unmet, {
  required bool compilationModeFlag,
}) {
  String describe(String? value) => value == null ? 'its default' : value;
  final lines = <String>[];
  final routes = <String>[];
  for (final option in unmet) {
    lines.add(
      '  --${option.name}: `bazel run` set ${describe(option.run)}, the app '
      'build would get ${describe(option.build)}',
    );
    for (final value in option.runValues) {
      routes.add(
        option.name == 'compilation_mode' && compilationModeFlag
            ? '-c $value'
            : '--build-arg=${option.flag(value)}',
      );
    }
  }
  return 'Options given to `bazel run` do not reach the builds flutter_bazel '
      'runs:\n'
      '${lines.join('\n')}\n'
      'The options before `--` configure only the build of flutter_bazel '
      'itself; it builds the app with a bazel command of its own. Pass them '
      'to flutter_bazel instead, after `--`:\n'
      '  ${routes.join(' ')}\n'
      'An option from a `run:` line of a .bazelrc counts as given to '
      '`bazel run`.';
}

/// The invocation id of the newest profile Bazel wrote to [outputBase], read
/// from the profile's own header (`otherData.build_id`), so that it is the
/// same answer whether `command.profile.gz` is a link or a copy.
///
/// Null when there is no such profile, or its header cannot be read (a
/// profile still being written by a command that is running); [why] then
/// says which.
Future<String?> newestProfileInvocation(
  String outputBase, {
  void Function(String why)? why,
}) async {
  final file = File(p.join(outputBase, 'command.profile.gz'));
  if (!file.existsSync()) {
    why?.call('${file.path} does not exist');
    return null;
  }
  final header = StringBuffer();
  try {
    await for (final chunk
        in file.openRead().transform(gzip.decoder).transform(utf8.decoder)) {
      header.write(chunk);
      if (header.length > 4096) break;
    }
  } on FileSystemException catch (e) {
    why?.call('${file.path} could not be read: ${e.message}');
    return null;
  } on FormatException catch (e) {
    why?.call('${file.path} could not be decoded: ${e.message}');
    return null;
  }
  final id = RegExp(
    r'"build_id"\s*:\s*"([^"]+)"',
  ).firstMatch(header.toString())?.group(1);
  if (id == null) why?.call('${file.path} names no invocation');
  return id;
}

/// A fresh invocation id, for a command whose profile has to be recognised.
String newInvocationId([Random? random]) {
  final r = random ?? Random.secure();
  final bytes = [for (var i = 0; i < 16; i++) r.nextInt(256)];
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')];
  return [
    hex.sublist(0, 4).join(),
    hex.sublist(4, 6).join(),
    hex.sublist(6, 8).join(),
    hex.sublist(8, 10).join(),
    hex.sublist(10).join(),
  ].join('-');
}

/// What `bazel run` was given, for a tool `bazel run` started.
class BazelRunOptions {
  final BazelRunOptionsRunner _bazel;
  final String _workspace;
  final String _outputBase;
  final String Function() _newInvocationId;

  /// The options `bazel run` was given beyond every build's (see
  /// [optionsGivenToRun]).
  final Map<String, String?> given;

  BazelRunOptions._(
    this._bazel,
    this._workspace,
    this._outputBase,
    this._newInvocationId,
    this.given,
  );

  /// Reads what `bazel run` was given, or returns null when `bazel run` did
  /// not start this process.
  ///
  /// `bazel run` sets `BUILD_EXECROOT` and `BUILD_ID` for the program it
  /// runs; a `bazel_env` launcher and a direct launch set neither, and nothing
  /// was given that could be lost. (`BUILD_ID` alone is not enough: CI
  /// systems set it too.)
  ///
  /// Call it before anything else in the command runs bazel: the first
  /// command that analyses replaces the run's configuration.
  ///
  /// Throws [DevToolException] when what `bazel run` was given cannot be told.
  static Future<BazelRunOptions?> read({
    required BazelRunOptionsRunner bazel,
    required String workspace,
    Map<String, String>? environment,
    String Function()? invocationIds,
  }) async {
    final env = environment ?? Platform.environment;
    final execRoot = env['BUILD_EXECROOT'];
    final runId = env['BUILD_ID'];
    if (execRoot == null ||
        execRoot.isEmpty ||
        runId == null ||
        runId.isEmpty) {
      return null;
    }
    // `<output base>/execroot/<workspace name>`.
    final outputBase = p.dirname(p.dirname(execRoot));
    final newId = invocationIds ?? newInvocationId;
    final reader = _ConfigurationReader(bazel, workspace, outputBase);

    final run = await reader.read(invocation: runId, what: '`bazel run`');
    final baselineId = newId();
    final baseline = await reader.analyseAndRead(
      flags: const [],
      invocation: baselineId,
      what: 'a build given no options',
    );
    return BazelRunOptions._(
      bazel,
      workspace,
      outputBase,
      newId,
      optionsGivenToRun(run: run, baseline: baseline),
    );
  }

  /// Refuses, naming each, any option `bazel run` was given that a build with
  /// [flags] would not get.
  ///
  /// [flags] are the options of the tool's build, as it passes them: the
  /// check makes that build's configuration with `bazel build --nobuild` and
  /// reads it, which the build after it reuses, as its options are the same.
  /// Nothing is run when `bazel run` was given nothing.
  ///
  /// [compilationModeFlag] is whether the command takes `-c` itself.
  ///
  /// Throws [DevToolException].
  Future<void> requireReach(
    List<String> flags, {
    required bool compilationModeFlag,
  }) async {
    if (given.isEmpty) return;
    final build =
        await _ConfigurationReader(
          _bazel,
          _workspace,
          _outputBase,
        ).analyseAndRead(
          flags: flags,
          invocation: _newInvocationId(),
          what: 'flutter_bazel\'s own build',
        );
    final unmet = unmetRunOptions(given: given, build: build);
    if (unmet.isEmpty) return;
    throw DevToolException(
      unmetRunOptionsMessage(unmet, compilationModeFlag: compilationModeFlag),
    );
  }
}

/// Reads a command's top-level configuration off the Bazel server, refusing
/// when it cannot be sure the configuration is that command's.
class _ConfigurationReader {
  final BazelRunOptionsRunner _bazel;
  final String _workspace;
  final String _outputBase;

  _ConfigurationReader(this._bazel, this._workspace, this._outputBase);

  /// Makes the top-level configuration of [flags] with an analysis that
  /// builds nothing, under [invocation], and reads it.
  Future<ConfigurationOptions> analyseAndRead({
    required List<String> flags,
    required String invocation,
    required String what,
  }) async {
    final args = [
      'build',
      '--nobuild',
      '--invocation_id=$invocation',
      ...flags,
    ];
    final result = await _bazel(args, workingDirectory: _workspace);
    if (result.exitCode != 0) {
      throw DevToolException(
        'Could not make the configuration of $what, to check that the '
        'options given to `bazel run` reach flutter_bazel\'s builds.\n'
        '  cd $_workspace && bazel ${args.join(' ')}\n'
        '  exit ${result.exitCode}\n'
        '${_tail(result.stderr as String)}',
      );
    }
    return read(invocation: invocation, what: what);
  }

  /// The top-level configuration the server holds, which has to be the one
  /// the command [invocation] made.
  Future<ConfigurationOptions> read({
    required String invocation,
    required String what,
  }) async {
    final result = await _bazel([
      'config',
      '--dump_all',
      '--output=json',
    ], workingDirectory: _workspace);
    if (result.exitCode != 0) {
      throw DevToolException(
        'Could not read the configuration of $what, to check that the options '
        'given to `bazel run` reach flutter_bazel\'s builds.\n'
        '  cd $_workspace && bazel config --dump_all --output=json\n'
        '  exit ${result.exitCode}\n'
        '${_tail(result.stderr as String)}',
      );
    }
    // After the read, not before: a command that replaced the configurations
    // before the read finished first, and so is the newest profile now.
    String? notOurs;
    final newest = await newestProfileInvocation(
      _outputBase,
      why: (why) => notOurs = why,
    );
    if (newest != invocation) {
      notOurs ??= 'the newest profile there is invocation $newest\'s';
      throw _unconfirmed(
        what,
        'the newest command profile in the output base is not its own '
        '($notOurs)',
      );
    }
    String? ambiguous;
    final configuration = topLevelConfiguration(
      result.stdout as String,
      why: (why) => ambiguous = why,
    );
    if (configuration == null) throw _unconfirmed(what, ambiguous!);
    return configuration;
  }

  DevToolException _unconfirmed(String what, String because) =>
      DevToolException(
        'Could not tell which options `bazel run` gave, so flutter_bazel '
        'cannot check that they reach the app\'s build: reading the '
        'configuration of $what, $because.\n'
        'Usually another bazel command used this workspace\'s Bazel server '
        'in between; run the command again. It also happens when this '
        'Bazel writes no profiles to its output base ($_outputBase), as with '
        '`--profile` or `--nogenerate_json_trace_profile`, or when startup '
        'options on the `bazel run` command line give flutter_bazel\'s bazel '
        'commands another server. Launched without `bazel run` (through '
        'bazel_env, say), flutter_bazel has nothing to check.',
      );
}

String _tail(String text) {
  final lines = const LineSplitter().convert(text.trim());
  return lines.skip(max(0, lines.length - 20)).join('\n');
}
