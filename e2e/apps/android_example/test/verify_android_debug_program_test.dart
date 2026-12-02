/// Verifies how a `-c dbg` APK of `flutter_android_app` stores the app's Dart
/// program: `kernel_blob.bin`, `isolate_snapshot_data` and `vm_snapshot_data`
/// are stored uncompressed, so repackaging the APK after a Dart edit does not
/// deflate the kernel, and deflated under
/// `--@rules_flutter//flutter:compress_android_debug_program`. Both APKs are
/// 16 KB-aligned, as `zipalign -c -P 16 4` checks.
///
/// The arguments are the runfiles paths of the stored APK and the compressed
/// one.
library;

import 'dart:io';

import 'package:rules_flutter_e2e_testing/bundle_check.dart';
import 'package:rules_flutter_e2e_testing/runfiles_paths.dart';
import 'package:rules_flutter_e2e_testing/zip_entries.dart';
import 'package:runfiles/runfiles.dart';

const _program = [
  'flutter_assets/isolate_snapshot_data',
  'flutter_assets/kernel_blob.bin',
  'flutter_assets/vm_snapshot_data',
];

final _check = BundleCheck();

/// The `zipalign` of the Android SDK Bazel resolved.
String _zipalign() {
  final key = Platform.environment['ZIPALIGN_RUNFILE'];
  if (key == null || key.isEmpty) {
    stderr.writeln('ZIPALIGN_RUNFILE is not set');
    exit(1);
  }
  return Runfiles.create().rlocation(key);
}

/// The `flutter_assets` entries of [entries], for a failure to show.
String _assets(List<ZipEntry> entries) {
  final assets = [
    for (final entry in entries)
      if (entry.name.contains('flutter_assets')) entry.name,
  ];
  return assets.isEmpty
      ? 'none under flutter_assets'
      : 'under flutter_assets ${assets.take(20).join(', ')}';
}

void _checkApk(String label, String rlocationPath, {required bool stored}) {
  final apk = requireRunfile(rlocationPath, what: '$label APK');
  final entries = zipEntries(File(apk).readAsBytesSync());
  // A zip entry's path is separated by '/' (APPNOTE 4.4.17), and Android's
  // AssetManager finds nothing by any other.
  final backslashed = [
    for (final entry in entries)
      if (entry.name.contains(r'\')) entry.name,
  ];
  _check.expect(
    '$label APK: every entry path is separated by /',
    condition: backslashed.isEmpty,
    detail:
        '${backslashed.length} are not, such as '
        '${backslashed.take(5).join(', ')}',
  );
  for (final name in _program) {
    final matches = [
      for (final entry in entries)
        if (entry.name.endsWith('/$name')) entry,
    ];
    if (matches.length != 1) {
      final file = name.split('/').last;
      final alike = [
        for (final entry in entries)
          if (entry.name.contains(file)) entry.name,
      ];
      final named = alike.isEmpty
          ? 'none names $file'
          : 'these name $file: ${alike.join(', ')}';
      _check.fail(
        '$label APK: ${matches.length} entries end in $name, not one; '
        '$named (${entries.length} entries in all, ${_assets(entries)})',
      );
      continue;
    }
    final entry = matches.single;
    // An empty file is stored either way, and the CRC-32 of nothing is 0.
    if (entry.crc32 == 0 && !stored) {
      _check.pass('$label APK: ${entry.name} is empty, so stored either way');
      continue;
    }
    _check.expect(
      '$label APK: ${entry.name} is ${stored ? 'stored' : 'deflated'}',
      condition: entry.stored == stored,
      detail: 'method ${entry.method}, not ${stored ? 0 : 8}',
    );
  }
  final aligned = Process.runSync(_zipalign(), ['-c', '-P', '16', '4', apk]);
  _check.expect(
    '$label APK is 16 KB-aligned',
    condition: aligned.exitCode == 0,
    detail: '${aligned.stdout}${aligned.stderr}'.trim(),
  );
}

void main(List<String> args) {
  if (args.length != 2) {
    stderr.writeln(
      'usage: verify_android_debug_program_test <stored apk> <compressed apk>',
    );
    exit(2);
  }
  _checkApk('default', args[0], stored: true);
  _checkApk('compress_android_debug_program', args[1], stored: false);
  _check.finish('The debug program is stored as the flag says.');
}
