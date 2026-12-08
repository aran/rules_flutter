// Tagged `runfiles`: the tool under test imports `package:runfiles`, which
// Bazel supplies via the `@rules_dart//dart/runfiles` dep its `dart_test`
// declares. A bare `dart test` resolves only this package's pubspec, where that
// import does not exist, so the file fails to load rather than failing a test.
// Coverage comes from //flutter/private/tools:flutter_test_runner_test.
@Tags(['runfiles'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kernel_list/kernel_list.dart';
import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';
import 'package:test_cpu/test_cpu.dart';

// Imported under a prefix rather than plainly: this script is a `main`, and so
// is the test. Each public member of the runner is public because it is
// reachable from here and nowhere else — see their docstrings.
import '../flutter_test_runner.dart' as runner;

/// A VM service that answers exactly the two RPCs coverage collection makes.
///
/// Real enough to be worth having: it speaks JSON-RPC over a real WebSocket on
/// a real loopback port, so the transport, the framing, and the id/response
/// pairing in `_VmServiceRpc` are all under test rather than mocked away. Each
/// RPC can be told to answer with a JSON-RPC `error` or with a structurally
/// wrong `result`, which is how the tests below reach both failure classes.
class _FakeVmService {
  _FakeVmService._(this._server) {
    _server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      // `collectCoverage` closes the socket from its `finally`, including
      // while unwinding a failure, so a mid-conversation close is expected
      // rather than an error.
      socket.listen(
        (raw) {
          final message = json.decode(raw as String) as Map<String, dynamic>;
          final method = message['method'] as String;
          final id = message['id'];
          requests[method] = message['params'] as Map<String, dynamic>?;
          final handler = handlers[method];
          if (handler == null) {
            socket.add(
              json.encode({
                'jsonrpc': '2.0',
                'id': id,
                'error': {'code': -32601, 'message': 'unexpected RPC: $method'},
              }),
            );
            return;
          }
          socket.add(json.encode({'jsonrpc': '2.0', 'id': id, ...handler()}));
        },
        onDone: () {},
        cancelOnError: true,
      );
    });
  }

  final HttpServer _server;

  /// Keyed by RPC method; each returns the `result`/`error` half of a reply.
  final handlers = <String, Map<String, dynamic> Function()>{};

  /// The params of the last request for each RPC method.
  final requests = <String, Map<String, dynamic>?>{};

  Uri get httpUri => Uri.parse('http://127.0.0.1:${_server.port}/');

  static Future<_FakeVmService> start() async =>
      _FakeVmService._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  Future<void> stop() => _server.close(force: true);
}

/// One script with a hit on line 5 and a miss on line 7, and a block starting
/// on each that ran on 5 and not on 7, and a `dart:` one.
Map<String, dynamic> _oneScriptReport() => {
  'result': {
    'scripts': [
      {'id': 'script-1', 'uri': 'package:pkg/a.dart'},
      {'id': 'script-2', 'uri': 'dart:core'},
    ],
    'ranges': [
      {
        'scriptIndex': 0,
        'coverage': {
          'hits': [5],
          'misses': [7],
        },
        'branchCoverage': {
          'hits': [5],
          'misses': [7],
        },
      },
      {
        'scriptIndex': 1,
        'coverage': {
          'hits': [3],
          'misses': const [],
        },
        'branchCoverage': {
          'hits': [3],
          'misses': const [],
        },
      },
    ],
  },
};

void main() {
  late _FakeVmService vm;

  setUp(() async {
    vm = await _FakeVmService.start();
    vm.handlers['getVM'] = () => {
      'result': {
        'isolates': [
          {'id': 'iso-1'},
        ],
      },
    };
    vm.handlers['getSourceReport'] = _oneScriptReport;
  });

  tearDown(() => vm.stop());

  group('collectCoverage', () {
    test(
      'reports each line and branch as package:coverage does, leaving out '
      'dart:',
      () async {
        expect(await runner.collectCoverage(vm.httpUri), {
          'type': 'CodeCoverage',
          'coverage': [
            {
              'source': 'package:pkg/a.dart',
              'hits': [5, 1, 7, 0],
              'branchHits': [5, 1, 7, 0],
            },
          ],
        });
      },
    );

    test('reports no branches for a script the VM recorded none in', () async {
      vm.handlers['getSourceReport'] = () {
        final report = _oneScriptReport();
        for (final range in report['result']['ranges'] as List) {
          (range as Map).remove('branchCoverage');
        }
        return report;
      };

      expect(await runner.collectCoverage(vm.httpUri), {
        'type': 'CodeCoverage',
        'coverage': [
          {
            'source': 'package:pkg/a.dart',
            'hits': [5, 1, 7, 0],
          },
        ],
      });
    });

    test('asks for lines and branches of every library, by line, compiled or '
        'not', () async {
      await runner.collectCoverage(vm.httpUri);

      final request = vm.requests['getSourceReport']!;
      expect(request['libraryFilters'], isNull);
      expect(request['reportLines'], isTrue);
      expect(request['forceCompile'], isTrue);
      expect(request['reports'], ['Coverage', 'BranchCoverage']);
    });

    test('reports an isolate group once', () async {
      vm.handlers['getVM'] = () => {
        'result': {
          'isolates': [
            {'id': 'iso-1', 'isolateGroupId': 'group-1'},
            {'id': 'iso-2', 'isolateGroupId': 'group-1'},
          ],
        },
      };

      final hits = await runner.collectCoverage(vm.httpUri);
      expect(hits['coverage'], hasLength(1));
    });

    // These must raise rather than report: a report missing an isolate, or
    // missing a file inside one, is indistinguishable downstream from a
    // complete one, so the run reads as green with a coverage number that was
    // never measured. The empty-report check only catches losing everything.

    test(
      'raises when an isolate refuses to report, rather than omitting it',
      () async {
        vm.handlers['getSourceReport'] = () => {
          'error': {'code': 112, 'message': 'isolate must be runnable'},
        };

        await expectLater(
          runner.collectCoverage(vm.httpUri),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('getSourceReport'), contains('must be runnable')),
            ),
          ),
        );
      },
    );

    test(
      'raises on a malformed report instead of reading it as empty coverage',
      () async {
        vm.handlers['getSourceReport'] = () => {
          'result': {
            'scripts': [
              {'id': 'script-1', 'uri': 42},
            ],
            'ranges': const [],
          },
        };

        await expectLater(
          runner.collectCoverage(vm.httpUri),
          throwsA(isA<TypeError>()),
        );
      },
    );
  });

  group('CoverageRun', () {
    late Directory scratch;
    setUp(() => scratch = Directory.systemTemp.createTempSync('coverage_run'));
    tearDown(() => scratch.deleteSync(recursive: true));

    final runfiles = Runfiles.create();
    const built = {
      'FLUTTER_TEST_COVERAGE_CONVERTER': '_main/converter',
      'FLUTTER_TEST_COVERAGE_SOURCES': '_main/sources.json',
    };

    test('is none unless the test was built for coverage', () {
      expect(
        runner.CoverageRun.of(runfiles, const {}, {
          'COVERAGE_DIR': scratch.path,
        }),
        isNull,
      );
    });

    test('is none when Bazel collects none, as under bazel run', () {
      expect(runner.CoverageRun.of(runfiles, built, const {}), isNull);
    });

    test('collects outside COVERAGE_DIR, which Bazel reads whole', () {
      final coverageDir = Directory('${scratch.path}/coverage')..createSync();
      final run = runner.CoverageRun.of(runfiles, built, {
        'COVERAGE_DIR': coverageDir.path,
        'TEST_TMPDIR': scratch.path,
      })!;
      run.writeHits({'type': 'CodeCoverage', 'coverage': const []});

      expect(run.collected, isTrue);
      expect(run.hitmaps, isNot(startsWith(coverageDir.path)));
      expect(File('${run.hitmaps}/flutter_tester.json').existsSync(), isTrue);
      expect(coverageDir.listSync(), isEmpty);
    });
  });

  group('libraryPathEnvironment', () {
    test('sets nothing without a staged directory', () {
      expect(
        runner.libraryPathEnvironment(const [], const {}, 'macos'),
        isEmpty,
      );
      expect(
        runner.libraryPathEnvironment(const [], const {}, 'windows'),
        isEmpty,
      );
    });

    test('names the directory on each host loader path', () {
      expect(
        runner.libraryPathEnvironment(['/r/x.native'], const {}, 'macos'),
        {'DYLD_LIBRARY_PATH': '/r/x.native'},
      );
      expect(
        runner.libraryPathEnvironment(['/r/x.native'], const {}, 'linux'),
        {'LD_LIBRARY_PATH': '/r/x.native'},
      );
    });

    test('goes ahead of the path the caller set', () {
      expect(
        runner.libraryPathEnvironment(
          ['/r/x.native'],
          const {
            'LD_LIBRARY_PATH': '/usr/local/lib',
          },
          'linux',
        ),
        {'LD_LIBRARY_PATH': '/r/x.native:/usr/local/lib'},
      );
    });

    test(
      'puts a Windows directory on PATH, spelled and joined for Windows',
      () {
        expect(
          runner.libraryPathEnvironment(
            ['C:/b/x.native', 'C:/b/y.native'],
            const {'PATH': r'C:\Windows;C:\bin'},
            'windows',
          ),
          {'PATH': r'C:\b\x.native;C:\b\y.native;C:\Windows;C:\bin'},
        );
      },
    );

    test('keeps the spelling of the Windows variable the caller has', () {
      expect(
        runner.libraryPathEnvironment(
          ['C:/b/x.native'],
          const {'Path': r'C:\Windows'},
          'windows',
        ),
        {'Path': r'C:\b\x.native;C:\Windows'},
      );
    });

    test('makes a Windows PATH of the directory alone when there is none', () {
      expect(
        runner.libraryPathEnvironment(['C:/b/x.native'], const {}, 'windows'),
        {'PATH': r'C:\b\x.native'},
      );
    });

    test('refuses a host it has no loader path for', () {
      expect(
        () => runner.libraryPathEnvironment(['/r/x'], const {}, 'fuchsia'),
        throwsUnsupportedError,
      );
    });
  });

  group('nativeLibraryDirectories', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('native_dirs'));
    tearDown(() => tmp.deleteSync(recursive: true));

    Runfiles manifest(Map<String, String> entries) =>
        Runfiles.fromState(manifest: entries);

    test('finds a library\'s directory through a manifest-only runfiles', () {
      final dll = File('${tmp.path}/out/x.native/native_add.dll')
        ..createSync(recursive: true);
      final other = File('${tmp.path}/out/y.native/other.dll')
        ..createSync(recursive: true);

      final dirs = runner.nativeLibraryDirectories(
        manifest({
          '_main/x.native/native_add.dll': dll.path,
          '_main/x.native/same.dll': dll.path,
          '_main/y.native/other.dll': other.path,
        }),
        [
          '_main/x.native/native_add.dll',
          '_main/x.native/same.dll',
          '_main/y.native/other.dll',
        ],
      );

      expect(dirs, [dll.parent.path, other.parent.path]);
    });

    test('names a library the manifest does not list', () {
      expect(
        () => runner.nativeLibraryDirectories(manifest({}), [
          '_main/x.native/native_add.dll',
        ]),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('_main/x.native/native_add.dll'),
          ),
        ),
      );
    });

    test('names a library the manifest lists but is not on disk', () {
      expect(
        () => runner.nativeLibraryDirectories(
          manifest({'_main/x.native/a.dll': '${tmp.path}/gone/a.dll'}),
          ['_main/x.native/a.dll'],
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('_main/x.native/a.dll'), contains('gone/a.dll')),
          ),
        ),
      );
    });
  });

  group('a binary finds its own runfiles', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('runner_launch'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('in a directory beside it, with its launch data', () {
      final exe = '${tmp.path}/tool';
      File('$exe.runfiles/tool.launch.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"A": "1"}');

      final r = runner.runfilesBeside(exe)!;

      expect(runner.readLaunchEnvironment(r, exe), {'A': '1'});
    });

    test('in a manifest beside it when there is no directory', () {
      final exe = '${tmp.path}/tool';
      final data = File('${tmp.path}/elsewhere/data.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"B": "2"}');
      File(
        '$exe.runfiles_manifest',
      ).writeAsStringSync('tool.launch.json ${data.path}\n');

      final r = runner.runfilesBeside(exe)!;

      expect(runner.readLaunchEnvironment(r, exe), {'B': '2'});
    });

    test('in the manifest when the directory beside it holds none of them', () {
      // Bazel with no runfiles tree, as on Windows by default, still makes the
      // directory: a MANIFEST and empty directories, none of the files.
      final exe = '${tmp.path}/tool.exe';
      File('$exe.runfiles/MANIFEST').createSync(recursive: true);
      Directory('$exe.runfiles/_main').createSync();
      final data = File('${tmp.path}/elsewhere/data.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"C": "3"}');
      File(
        '$exe.runfiles_manifest',
      ).writeAsStringSync('tool.launch.json ${data.path}\n');

      final r = runner.runfilesBeside(exe)!;

      expect(runner.readLaunchEnvironment(r, exe), {'C': '3'});
    });

    test('under a .exe name, as on Windows', () {
      final exe = '${tmp.path}/tool.exe';
      File('$exe.runfiles/tool.launch.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"C": "3"}');

      final r = runner.runfilesBeside(exe)!;

      expect(runner.readLaunchEnvironment(r, exe), {'C': '3'});
    });

    test('and no other: nothing beside it is null, whatever the caller '
        'exported', () {
      expect(runner.runfilesBeside('${tmp.path}/tool'), isNull);
    });

    test('in a manifest whose paths hold a space and a backslash', () {
      // Bazel escapes such a line: it starts with a space, and `\s` and `\b`
      // stand for a space and a backslash in both of its paths.
      final exe = '${tmp.path}/my tool';
      final data = File('${tmp.path}/back\\slash dir/data.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"D": "4"}');
      final real = data.path.replaceAll(r'\', r'\b').replaceAll(' ', r'\s');
      File('$exe.runfiles_manifest').writeAsStringSync(
        'other/file /elsewhere/file\n'
        ' my\\stool.launch.json $real\n',
      );

      final r = runner.runfilesBeside(exe)!;

      expect(runner.readLaunchEnvironment(r, exe), {'D': '4'});
    });
  });

  group('the program flutter_tester runs', () {
    late Directory tmp;
    late Runfiles r;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('runner_program');
      r = Runfiles.fromState(directory: tmp.path, manifest: null);
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    File write(String name, String content) => File('${tmp.path}/$name')
      ..createSync(recursive: true)
      ..writeAsStringSync(content);

    test('is the kernel itself when it is not a list', () {
      write('t/test.dill', 'KERNEL');

      final program = runner.joinProgram(r, 't/test.dill', isList: false);

      expect(File(program.path).readAsStringSync(), 'KERNEL');
      program.close();
      expect(File('${tmp.path}/t/test.dill').existsSync(), isTrue);
    });

    test('joins the kernels of a list, in order', () {
      write('t/entry.dill', 'ENTRY|');
      write('m/a.dill', 'A|');
      write('m/b.dill', 'B');
      write('t/test.dill', '#@dill\nentry.dill\n../m/a.dill\n../m/b.dill\n');

      final program = runner.joinProgram(
        r,
        't/test.dill',
        isList: true,
        temporaryDirectory: tmp.path,
      );

      expect(File(program.path).readAsStringSync(), 'ENTRY|A|B');
      program.close();
    });

    test('a list naming a kernel that is not there fails, naming the flag '
        'that turns lists off', () {
      write('t/test.dill', '#@dill\nentry.dill\n');

      expect(
        () => runner.joinProgram(r, 't/test.dill', isList: true),
        throwsA(
          isA<KernelListException>().having(
            (e) => runner.joinFailure(e),
            'message',
            allOf(
              contains('flutter_test runner: cannot join the test'),
              contains('--@rules_dart//dart:kernel_list=false'),
              contains('entry.dill'),
            ),
          ),
        ),
      );
    });
  });

  group('waiting for flutter_tester to connect', () {
    const bound = Duration(milliseconds: 50);

    test(
      'times out when it neither connects nor exits, and says how long',
      () async {
        final outcome = await runner.awaitDialBack(
          connected: Completer<HttpRequest>().future,
          exited: Completer<int>().future,
          bound: bound,
        );

        expect(outcome, isA<runner.DialBackTimedOut>());
        expect(
          runner.dialBackFailure(outcome, bound),
          allOf(
            contains('did not connect'),
            contains('50 ms'),
            contains('killing'),
          ),
        );
      },
    );

    test('reports its exit code when it exits first', () async {
      final outcome = await runner.awaitDialBack(
        connected: Completer<HttpRequest>().future,
        exited: Future.value(7),
        bound: bound,
      );

      expect(outcome, isA<runner.TesterExited>());
      expect(
        runner.dialBackFailure(outcome, bound),
        contains('exited with code 7'),
      );
    });

    test('is bounded by the Bazel timeout when that is shorter', () {
      expect(
        runner.dialBackBound(const Duration(seconds: 20)),
        const Duration(seconds: 20),
      );
      expect(
        runner.dialBackBound(const Duration(minutes: 5)),
        const Duration(minutes: 2),
      );
    });
  });

  group('runSelection', () {
    const env = {
      'FLUTTER_TEST_INCLUDE_TAGS': 'golden\n!slow',
      'FLUTTER_TEST_EXCLUDE_TAGS': 'flaky',
      'DART_TEST_TAGS': 'a',
      'DART_TEST_EXCLUDE_TAGS': 'b',
    };

    test('a flutter_test reads the rule\'s attributes and the run\'s '
        'variables', () {
      final selection = runner.runSelection(env, isTest: true);

      expect(selection.fixedTags.include.toString(), contains('golden'));
      expect(selection.fixedTags.include.toString(), contains('!slow'));
      expect(selection.fixedTags.exclude.toString(), 'flaky');
      expect(selection.runTags.includeRaw, 'a');
      expect(selection.runTags.excludeRaw, 'b');
    });

    test('a flutter_tester_binary ignores the shell\'s DART_TEST_* '
        'variables', () {
      final selection = runner.runSelection(env, isTest: false);

      expect(selection.narrows, isFalse);
      expect(selection.fixedTags.selects, isFalse);
    });

    test('a flutter_test with no tag keys selects nothing away', () {
      final selection = runner.runSelection(const {}, isTest: true);

      expect(selection.narrows, isFalse);
      expect(selection.fixedTags.selects, isFalse);
    });

    test('an attribute entry that is not a selector is refused', () {
      expect(
        () => runner.runSelection(const {
          'FLUTTER_TEST_INCLUDE_TAGS': 'a &&',
        }, isTest: true),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('include_tags entry "a &&"'),
          ),
        ),
      );
    });
  });

  group('suiteAnnotationsOf', () {
    test('reads the annotations of the file', () {
      final tmp = Directory.systemTemp.createTempSync('lib_tags_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final file = File('${tmp.path}/a_test.dart')
        ..writeAsStringSync("@Tags(['x'])\nlibrary;\nvoid main() {}\n");

      expect(runner.suiteAnnotationsOf(file, 'pkg/a_test.dart').tags, {'x'});
    });
  });

  // Bazel keeps a test's wall time only; the runner records its CPU beside
  // the result, whatever the test's own outcome.
  group('recordCpu', () {
    test('writes the annotation and keeps the exit status', () {
      final annotations = Directory.systemTemp.createTempSync('annotations_');
      addTearDown(() => annotations.deleteSync(recursive: true));
      final cpu = TestCpu.start({
        'TEST_UNDECLARED_OUTPUTS_ANNOTATIONS_DIR': annotations.path,
      });

      expect(runner.recordCpu(cpu, 3), 3);
      final line = File(
        '${annotations.path}/${TestCpu.fileName}',
      ).readAsStringSync();
      final times =
          (jsonDecode(line) as Map<String, Object?>)['test_cpu']
              as Map<String, Object?>;
      expect(times['user_ms'], isA<int>());
      expect(times['system_ms'], isA<int>());
    });

    test('records nothing outside a test', () {
      expect(runner.recordCpu(null, 0), 0);
    });

    test('fails the attempt when the annotation cannot be written', () {
      final missing = Directory.systemTemp.createTempSync('annotations_');
      missing.deleteSync();
      final cpu = TestCpu.start({
        'TEST_UNDECLARED_OUTPUTS_ANNOTATIONS_DIR': missing.path,
      });

      expect(runner.recordCpu(cpu, 0), 1);
    });
  });
}
