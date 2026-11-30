import 'dart:io';

import 'package:flutter_rule_tools/copy_input.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('copy_input_test_'));
  tearDown(() => root.deleteSync(recursive: true));

  String path(String relative) => '${root.path}/$relative';

  test('copies a plain file', () {
    File(path('a.txt')).writeAsStringSync('plain');
    copyInput(path('a.txt'), path('b.txt'));
    expect(File(path('b.txt')).readAsStringSync(), 'plain');
  });

  test('copies what a file symlink points to, not the link', () {
    File(path('target.txt')).writeAsStringSync('linked');
    Link(path('link.txt')).createSync(path('target.txt'));
    copyInput(path('link.txt'), path('copy.txt'));
    expect(FileSystemEntity.isLinkSync(path('copy.txt')), isFalse);
    expect(File(path('copy.txt')).readAsStringSync(), 'linked');
  });

  test('copies a file reached through a link to a directory', () {
    Directory(path('real')).createSync();
    File(path('real/in.txt')).writeAsStringSync('in a linked directory');
    Link(path('dir_link')).createSync(path('real'));
    copyInput(path('dir_link/in.txt'), path('copy.txt'));
    expect(File(path('copy.txt')).readAsStringSync(), 'in a linked directory');
  });

  test('copies through a chain of links', () {
    File(path('target.txt')).writeAsStringSync('chained');
    Link(path('one')).createSync(path('target.txt'));
    Link(path('two')).createSync(path('one'));
    copyInput(path('two'), path('copy.txt'));
    expect(File(path('copy.txt')).readAsStringSync(), 'chained');
  });

  test('replaces a file already at the destination', () {
    File(path('a.txt')).writeAsStringSync('new');
    File(path('b.txt')).writeAsStringSync('old');
    copyInput(path('a.txt'), path('b.txt'));
    expect(File(path('b.txt')).readAsStringSync(), 'new');
  });

  test('a source that does not exist is an error', () {
    expect(
      () => copyInput(path('missing.txt'), path('b.txt')),
      throwsA(isA<FileSystemException>()),
    );
  });
}
