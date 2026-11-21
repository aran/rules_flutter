import 'dart:convert';
import 'dart:io';

import 'package:flutter_bazel_dev_tool/bazel_run_options.dart';
import 'package:flutter_bazel_dev_tool/dev_tool_exception.dart';
import 'package:flutter_bazel_dev_tool/runfiles_helper.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A recording of `bazel config --dump_all --output=json`, in a copy of
/// `e2e/smoke` with a `string_flag` at `//reach:flavor` (default `free`):
///
///  * `run`: right after `bazel run --//reach:flavor=paid --copt=-DE2E_REACH
///    @rules_flutter//tools/dev_tool:flutter_bazel -- --help`. It holds the
///    exec configurations and transitioned ones the tool's own build made.
///  * `baseline`: right after `bazel build --nobuild`.
///  * `build_without`: right after `bazel build --nobuild -c dbg
///    --@rules_flutter//flutter:dev_tool_support=true`, a `flutter_bazel
///    build -c dbg` given no `--build-arg`.
///  * `build_with`: the same with `--build-arg=--//reach:flavor=paid
///    --build-arg=--copt=-DE2E_REACH`.
String recording(String name) {
  final key =
      'rules_flutter/tools/dev_tool/test/fixtures/bazel_config/$name.json';
  final path = resolveRunfile(key);
  if (path == null) {
    throw StateError(
      'Could not resolve $key from runfiles: run these tests with '
      '`bazel test //tools/dev_tool:bazel_run_options_test`.',
    );
  }
  return File(path).readAsStringSync();
}

ConfigurationOptions topLevel(String name) =>
    topLevelConfiguration(recording(name))!;

void main() {
  group('topLevelConfiguration', () {
    test('picks the configuration the command\'s options made', () {
      final run = topLevel('run');
      expect(run['//reach:flavor'], 'paid');
      expect(run['copt'], '[-DE2E_REACH]');
      expect(run['compilation_mode'], 'fastbuild');
    });

    test('says why when the server holds none', () {
      String? why;
      expect(topLevelConfiguration('[]', why: (w) => why = w), isNull);
      expect(why, contains('no configuration'));
    });

    test('says why when the server holds two', () {
      final dump = jsonDecode(recording('baseline')) as List;
      final candidate = dump.firstWhere(
        (c) =>
            c['isExec'] == false &&
            (c['fragmentOptions'] as List).any(
              (f) => (f['name'] as String).endsWith(r'$TestOptions'),
            ),
      );
      final other = jsonDecode(jsonEncode(candidate)) as Map<String, Object?>;
      other['configHash'] = 'other';
      String? why;
      expect(
        topLevelConfiguration(
          jsonEncode([...dump, other]),
          why: (w) => why = w,
        ),
        isNull,
      );
      expect(why, contains('2 configurations'));
    });
  });

  group('optionsGivenToRun', () {
    // The baseline is made by `bazel build`, the run by `bazel run`: nothing
    // else may differ, or every launch would be refused.
    test('is exactly what `bazel run` was given', () {
      expect(
        optionsGivenToRun(run: topLevel('run'), baseline: topLevel('baseline')),
        {'//reach:flavor': 'paid', 'copt': '[-DE2E_REACH]'},
      );
    });

    test('is empty for a run given nothing', () {
      expect(
        optionsGivenToRun(
          run: topLevel('baseline'),
          baseline: topLevel('baseline'),
        ),
        isEmpty,
      );
    });

    test('leaves out --run_under, which is about running the tool', () {
      final baseline = topLevel('baseline');
      expect(
        optionsGivenToRun(
          run: {...baseline, 'run_under': 'env -u CI'},
          baseline: baseline,
        ),
        isEmpty,
      );
    });

    test('a Starlark flag returned to its default is given as null', () {
      final baseline = {...topLevel('baseline'), '//reach:flavor': 'paid'};
      final run = {...baseline}..remove('//reach:flavor');
      expect(optionsGivenToRun(run: run, baseline: baseline), {
        '//reach:flavor': null,
      });
    });
  });

  group('unmetRunOptions', () {
    final given = optionsGivenToRun(
      run: topLevel('run'),
      baseline: topLevel('baseline'),
    );

    test('names each option the tool\'s build lacks', () {
      final unmet = unmetRunOptions(
        given: given,
        build: topLevel('build_without'),
      );
      expect(
        [for (final u in unmet) (u.name, u.run, u.build)],
        [('//reach:flavor', 'paid', null), ('copt', '[-DE2E_REACH]', '[]')],
      );
    });

    // The tool's own `-c dbg` and dev tool support differ from the run, and
    // were not given to `bazel run`, so they are not in the way.
    test('is empty once the build gets them through --build-arg', () {
      expect(
        unmetRunOptions(given: given, build: topLevel('build_with')),
        isEmpty,
      );
    });
  });

  group('unmetRunOptionsMessage', () {
    test('names each option and its --build-arg', () {
      final message = unmetRunOptionsMessage(
        unmetRunOptions(
          given: optionsGivenToRun(
            run: topLevel('run'),
            baseline: topLevel('baseline'),
          ),
          build: topLevel('build_without'),
        ),
        compilationModeFlag: true,
      );
      expect(
        message,
        contains(
          '--//reach:flavor: `bazel run` set paid, the app build would get '
          'its default',
        ),
      );
      expect(
        message,
        contains(
          '--build-arg=--//reach:flavor=paid --build-arg=--copt=-DE2E_REACH',
        ),
      );
    });

    test('passes only the list values the build lacks', () {
      const option = UnmetRunOption(
        name: 'copt',
        run: '[-DA, -DB]',
        build: '[-DA]',
      );
      expect(option.runValues, ['-DB']);
    });

    test('takes the compilation mode as the command\'s own -c', () {
      const unmet = [
        UnmetRunOption(name: 'compilation_mode', run: 'opt', build: 'dbg'),
      ];
      expect(
        unmetRunOptionsMessage(unmet, compilationModeFlag: true),
        contains('  -c opt\n'),
      );
      expect(
        unmetRunOptionsMessage(unmet, compilationModeFlag: false),
        contains('--build-arg=--compilation_mode=opt'),
      );
    });
  });

  group('newestProfileInvocation', () {
    late Directory outputBase;
    setUp(() => outputBase = Directory.systemTemp.createTempSync('ob_'));
    tearDown(() => outputBase.deleteSync(recursive: true));

    test('reads the invocation off the profile\'s header', () async {
      writeProfile(outputBase.path, 'aaaa-1');
      expect(await newestProfileInvocation(outputBase.path), 'aaaa-1');
    });

    test('says why when there is no profile', () async {
      String? why;
      expect(
        await newestProfileInvocation(outputBase.path, why: (w) => why = w),
        isNull,
      );
      expect(why, contains('does not exist'));
    });

    test('says why when the profile cannot be decoded', () async {
      File(
        p.join(outputBase.path, 'command.profile.gz'),
      ).writeAsStringSync('not gzip');
      String? why;
      expect(
        await newestProfileInvocation(outputBase.path, why: (w) => why = w),
        isNull,
      );
      expect(why, contains('could not be decoded'));
    });
  });

  group('BazelRunOptions', () {
    late Directory outputBase;
    late FakeBazelServer server;
    var ids = 0;
    String nextId() => 'tool-${ids++}';
    setUp(() {
      ids = 0;
      outputBase = Directory.systemTemp.createTempSync('ob_');
      server = FakeBazelServer(outputBase.path);
    });
    tearDown(() => outputBase.deleteSync(recursive: true));

    Map<String, String> env({String runId = 'run-id'}) => {
      'BUILD_EXECROOT': p.join(outputBase.path, 'execroot', '_main'),
      'BUILD_ID': runId,
    };

    test('is not read outside `bazel run`', () async {
      // A CI system's BUILD_ID alone is not `bazel run`.
      expect(
        await BazelRunOptions.read(
          bazel: server.run,
          workspace: '/ws',
          environment: {'BUILD_ID': '42'},
        ),
        isNull,
      );
      expect(server.commands, isEmpty);
    });

    test('refuses an option that does not reach the build', () async {
      server.after('run-id', 'run');
      final options = (await BazelRunOptions.read(
        bazel: server.run,
        workspace: '/ws',
        environment: env(),
        invocationIds: nextId,
      ))!;
      expect(options.given, {
        '//reach:flavor': 'paid',
        'copt': '[-DE2E_REACH]',
      });
      await expectLater(
        options.requireReach([
          '-c',
          'dbg',
          '--@rules_flutter//flutter:dev_tool_support=true',
        ], compilationModeFlag: true),
        throwsA(
          isA<DevToolException>().having(
            (e) => e.message,
            'message',
            contains('--build-arg=--//reach:flavor=paid'),
          ),
        ),
      );
      // The tool's build's configuration, made under an id of its own, then
      // read.
      expect(server.commands.sublist(server.commands.length - 2), [
        [
          'build',
          '--nobuild',
          '--invocation_id=tool-1',
          '-c',
          'dbg',
          '--@rules_flutter//flutter:dev_tool_support=true',
        ],
        ['config', '--dump_all', '--output=json'],
      ]);
    });

    test('passes once the build gets them', () async {
      server.after('run-id', 'run');
      server.buildDump = (flags) => flags.isEmpty
          ? 'baseline'
          : flags.contains('--//reach:flavor=paid')
          ? 'build_with'
          : 'build_without';
      final options = (await BazelRunOptions.read(
        bazel: server.run,
        workspace: '/ws',
        environment: env(),
        invocationIds: nextId,
      ))!;
      await options.requireReach([
        '-c',
        'dbg',
        '--//reach:flavor=paid',
        '--copt=-DE2E_REACH',
      ], compilationModeFlag: true);
    });

    test('analyses nothing more for a run given nothing', () async {
      server.after('run-id', 'baseline');
      final options = (await BazelRunOptions.read(
        bazel: server.run,
        workspace: '/ws',
        environment: env(),
        invocationIds: nextId,
      ))!;
      final before = server.commands.length;
      await options.requireReach(['-c', 'dbg'], compilationModeFlag: true);
      expect(server.commands.length, before);
    });

    // Another client's command between `bazel run` and the read replaced
    // the run's configuration: what it holds is not the run's.
    test('refuses when another command ran in between', () async {
      server.after('someone-else', 'baseline');
      await expectLater(
        BazelRunOptions.read(
          bazel: server.run,
          workspace: '/ws',
          environment: env(),
          invocationIds: nextId,
        ),
        throwsA(
          isA<DevToolException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('invocation someone-else'),
              contains('run the command again'),
            ),
          ),
        ),
      );
    });
  });
}

/// Writes a profile for [invocation] as Bazel does, header first.
void writeProfile(String outputBase, String invocation) {
  File(p.join(outputBase, 'command.profile.gz')).writeAsBytesSync(
    gzip.encode(
      utf8.encode(
        '{"otherData":{"bazel_version":"release 9.3.0",'
        '"build_id":"$invocation"},"traceEvents":[\n',
      ),
    ),
  );
}

/// A Bazel server as the check sees it: the configurations it holds and the
/// newest profile it wrote.
class FakeBazelServer {
  final String outputBase;
  final List<List<String>> commands = [];

  /// The recording a `build --nobuild` with these flags leaves behind.
  String Function(List<String> flags) buildDump = (flags) =>
      flags.isEmpty ? 'baseline' : 'build_without';

  String _dump = '[]';

  FakeBazelServer(this.outputBase);

  /// The server as [invocation] left it, holding [recordingName].
  void after(String invocation, String recordingName) {
    writeProfile(outputBase, invocation);
    _dump = recording(recordingName);
  }

  Future<ProcessResult> run(
    List<String> args, {
    required String workingDirectory,
  }) async {
    commands.add(args);
    switch (args) {
      case ['config', '--dump_all', '--output=json']:
        return ProcessResult(0, 0, _dump, '');
      case ['build', '--nobuild', final id, ...final flags]:
        after(id.substring('--invocation_id='.length), buildDump(flags));
        return ProcessResult(0, 0, '', '');
    }
    throw StateError('unexpected bazel $args');
  }
}
