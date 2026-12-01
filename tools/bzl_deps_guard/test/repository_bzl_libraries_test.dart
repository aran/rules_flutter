/// Every `bzl_library` in rules_flutter lists, as direct `deps`, the libraries
/// of every file its sources `load()`, and nothing else.
///
/// Stardoc and other consumers of `bzl_library` follow `load()` statements
/// through the transitive `.bzl` files of a target's deps. A dep that is left
/// out works for as long as another target pulls the file in, and fails
/// without warning when that changes. See `bzl_library_deps.dart` for the
/// property and what it reads.
///
/// The packages every build that resolves a toolchain loads load nothing of
/// rules_flutter's rules (see "toolchain packages" below).
///
/// The BUILD files and `.bzl` files are those of every package a consumer's
/// copy of the module has, which `//:bzl_library_inputs` gathers package by
/// package (`inputs.bzl`).
library;

import 'dart:io';

import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';

import '../bzl_library_deps.dart';

/// Loads of other repositories that a library named for the file does not
/// cover. Each entry is an upstream gap; drop it when upstream closes it.
const _exceptions = ExternalExceptions(
  // The library that holds the file is named otherwise.
  library: {
    // A filegroup platforms calls essentially a bzl_library, with the
    // generated file it loads.
    '@platforms//host:constraints.bzl': '@platforms//host:constraints_lib',
    '@rules_android//providers:providers.bzl':
        '@rules_android//providers:providers_bzl',
    '@rules_java//java/common:java_common.bzl':
        '@rules_java//java/common:common',
    '@rules_java//java/common:java_info.bzl': '@rules_java//java/common:common',
    '@rules_java//java/common:proguard_spec_info.bzl':
        '@rules_java//java/common:proguard_spec_info_bzl',
    '@rules_java//java:java_import.bzl': '@rules_java//java:core_rules',
    '@rules_java//java:java_library.bzl': '@rules_java//java:core_rules',
    '@rules_jvm_external//:defs.bzl': '@rules_jvm_external//:implementation',
  },
  // No library a dependent may use holds the file.
  noLibrary: {
    '@rules_android//android:rules.bzl':
        'rules_android declares no bzl_library for android/rules.bzl',
    '@rules_android//mobile_install:mi.bzl':
        'rules_android\'s library for mobile_install/mi.bzl is visible to its '
        'own packages only',
    '@rules_android//rules:utils.bzl':
        'rules_android\'s library for rules/utils.bzl is visible to its own '
        'packages only',
    '@rules_apple//apple/internal:framework_import_support.bzl':
        'rules_apple\'s library for apple/internal/framework_import_support.bzl '
        'is not visible outside rules_apple',
    '@rules_apple//apple/internal:resources.bzl':
        'rules_apple\'s library for apple/internal/resources.bzl is not '
        'visible outside rules_apple',
    '@rules_apple//apple/internal/aspects:resource_aspect.bzl':
        'rules_apple\'s library for apple/internal/aspects/resource_aspect.bzl '
        'is not visible outside rules_apple',
    '@rules_kotlin//kotlin:android.bzl':
        'rules_kotlin declares no bzl_library for kotlin/android.bzl',
    '@rules_kotlin//kotlin:core.bzl':
        'rules_kotlin declares no bzl_library for kotlin/core.bzl',
  },
);

void main() {
  final runfiles = Runfiles.create(
    sourceRepository: Platform.environment['RUNFILES_SOURCE_REPO'] ?? '',
  );
  final rlocations = (Platform.environment['BZL_LIBRARY_INPUTS'] ?? '')
      .split(' ')
      .where((p) => p.isNotEmpty)
      .toList();

  // rlocation paths are `<repo>/<package>/<file>`.
  final texts = <String, String>{};
  final packages = <String>{};
  for (final rlocation in rlocations) {
    final path = rlocation.substring(rlocation.indexOf('/') + 1);
    texts[path] = File(runfiles.rlocation(rlocation)).readAsStringSync();
    if (path.endsWith('BUILD.bazel')) {
      packages.add(path.substring(0, path.length - '/BUILD.bazel'.length));
    }
  }

  final libraries = [
    for (final package in packages)
      ...bzlLibrariesOf(package, texts['$package/BUILD.bazel']!),
  ];

  test('the walk found the bzl_library targets', () {
    // Guards the guard: an empty walk would pass everything below.
    expect(
      packages,
      containsAll([
        'flutter',
        'flutter/private',
        'flutter/pub',
        'flutter/ext/go_router',
        'tools/e2e_testing',
      ]),
    );
    expect(libraries.length, greaterThan(100));
  });

  group('the packages every build resolving a toolchain loads', () {
    // Bazel loads, for every registered toolchain, the package of its
    // `toolchain_type`, the packages of its `target_settings`, and those of
    // its constraints, whether or not the build has a Flutter target:
    // `@flutter_toolchains` names `//flutter` and
    // `//flutter/private/sdk_settings`. What they load, every build loads
    // (rules_dart's rules among it), so they load skylib alone. The registry's
    // own root package is generated, and checked in custom_sdks_test.bzl.
    const packages = ['flutter', 'flutter/private/sdk_settings'];

    // `inputs.bzl` is the one file of this module they load: it loads nothing,
    // which the last test below keeps true.
    const allowed = '//tools/bzl_deps_guard:inputs.bzl';

    for (final package in packages) {
      test('//$package loads skylib and nothing else', () {
        final build = texts['$package/BUILD.bazel']!;
        final loads = loadsOf(build);
        expect(loads, isNotEmpty, reason: 'the walk did not read the loads');
        expect(
          loads.where(
            (l) => !l.startsWith('@bazel_skylib//') && l != allowed,
          ),
          isEmpty,
          reason:
              '//$package is loaded by every build that resolves a toolchain. '
              'Its targets that need rules_flutter\'s rules are aliases to '
              'a package a build loads only when it uses them.',
        );
      });

      test('//$package applies no package metadata', () {
        // `REPO.bazel`'s default metadata is a target of the root package,
        // which loads rules_dart.
        expect(
          stripComments(texts['$package/BUILD.bazel']!),
          contains('package(default_package_metadata = [])'),
        );
      });
    }

    test('what they load of this module loads nothing', () {
      expect(loadsOf(texts['tools/bzl_deps_guard/inputs.bzl']!), isEmpty);
    });
  });

  test('every .bzl file is a src of a bzl_library', () {
    final missing = bzlFilesWithoutLibrary(libraries, [
      for (final path in texts.keys)
        Label.parse(
          path.substring(path.lastIndexOf('/') + 1),
          package: path.substring(0, path.lastIndexOf('/')),
        ),
    ]);
    if (missing.isNotEmpty) {
      fail(
        'Each .bzl file has a bzl_library, named for the file, so a user\'s '
        'own bzl_library can depend on it:\n${missing.join('\n')}',
      );
    }
  });

  test('every bzl_library lists exactly the libraries its sources load', () {
    final problems = checkBzlLibraries(
      libraries,
      readBzl: (file) =>
          texts['${file.pkg}/${file.name}'] ??
          (throw StateError('not an input of this test')),
      exceptions: _exceptions,
    );
    if (problems.isNotEmpty) {
      // One line each, whole: a matcher's failure message cuts a long list.
      fail(
        'A bzl_library depends on the library of each file it loads, '
        'directly: add the missing deps, drop the unneeded ones.\n'
        '${problems.join('\n')}',
      );
    }
  });
}
