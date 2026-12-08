import 'dart:io';

import 'package:runfiles/runfiles.dart';

/// Checks the LCOV report `bazel coverage --combined_report=lcov` wrote for
/// `//coverage/...` (the first argument) against the fixture's sources: it
/// covers exactly the sources the other arguments name, by their paths in the
/// workspace, each line of one marked `// covered` has hits and each marked
/// `// uncovered` has none, each line marked `// branch taken` starts a block
/// that ran and each marked `// branch not taken` only blocks that did not.
void main(List<String> args) {
  if (args.length < 2) {
    stderr.writeln('usage: check_report <lcov report> <source>...');
    exit(2);
  }
  final (lines: report, :branches) = _parse(File(args.first).readAsLinesSync());
  final expected = args.skip(1).toSet();
  final runfiles = Runfiles.create();
  final problems = <String>[];
  final reported = report.keys.toSet();
  if (reported.length != expected.length || !reported.containsAll(expected)) {
    problems.add(
      'the report covers ${reported.toList()..sort()}, '
      'not ${expected.toList()..sort()}',
    );
  }
  for (final path in expected) {
    final lines = File(runfiles.rlocation('_main/$path')).readAsLinesSync();
    final hits = report[path] ?? const {};
    final taken = branches[path] ?? const {};
    for (var i = 0; i < lines.length; i++) {
      final line = i + 1;
      final count = hits[line];
      if (lines[i].endsWith('// covered') && (count == null || count == 0)) {
        problems.add('$path:$line is not covered: ${lines[i].trim()}');
      }
      if (lines[i].endsWith('// uncovered') && count != 0) {
        final found = count ?? 'no entry';
        problems.add('$path:$line should be reported uncovered, has $found');
      }
      final branch = taken[line];
      if (lines[i].endsWith('// branch taken') &&
          (branch == null || branch == 0)) {
        final found = branch ?? 'no branch';
        problems.add('$path:$line should start a block that ran, has $found');
      }
      if (lines[i].endsWith('// branch not taken') && branch != 0) {
        final found = branch ?? 'no branch';
        problems.add(
          '$path:$line should start only blocks that never ran, has $found',
        );
      }
    }
  }
  if (problems.isNotEmpty) {
    stderr.writeln(problems.join('\n'));
    exit(1);
  }
  stdout.writeln('coverage report matches the fixture');
}

/// Hits by line, and branch hits by line, by source file.
({Map<String, Map<int, int>> lines, Map<String, Map<int, int>> branches})
_parse(List<String> lcov) {
  final lines = <String, Map<int, int>>{};
  final branches = <String, Map<int, int>>{};
  Map<int, int>? currentLines;
  Map<int, int>? currentBranches;
  for (final line in lcov) {
    if (line.startsWith('SF:')) {
      currentLines = lines.putIfAbsent(line.substring(3), () => {});
      currentBranches = branches.putIfAbsent(line.substring(3), () => {});
    } else if (line.startsWith('DA:') && currentLines != null) {
      final [number, count, ...] = line.substring(3).split(',');
      currentLines[int.parse(number)] = int.parse(count);
    } else if (line.startsWith('BRDA:') && currentBranches != null) {
      // `BRDA:<line>,<block>,<branch>,<count>`; `-` for a block never reached.
      final [number, _, _, count] = line.substring(5).split(',');
      final at = int.parse(number);
      final hits = count == '-' ? 0 : int.parse(count);
      currentBranches[at] = (currentBranches[at] ?? 0) + hits;
    } else if (line == 'end_of_record') {
      currentLines = null;
      currentBranches = null;
    }
  }
  return (lines: lines, branches: branches);
}
