/// `flutter_pub.annotation(<platform>_library = ...)` that cannot apply fails
/// where the user can see it, naming the package and the attribute.
///
/// **The property:** an annotation that replaces one platform's plugin
/// library is refused, and not ignored, when the replacement has nothing to
/// replace or two statements about the same library disagree. The refusal is
/// a failure of the build step that notices it, and says which package and
/// which attribute to change:
///
///  1. A package with a plugin overlay: the overlay supplies its own targets,
///     so there is no generated library to replace. Fails the package's
///     fetch.
///  2. A package that is not a plugin (its pubspec has no `flutter.plugin`
///     block) has no native library at all. Fails the fetch.
///  3. A platform its pubspec does not list under `flutter.plugin.platforms`
///     is one the plugin does not register on. Fails the fetch.
///  4. `android_library` with `android_deps`, or with `build_config_fields`,
///     which add to the library the replacement displaces. Fails the
///     extension, so every package of the hub.
///
/// A failed fetch fails only the package that is fetched (the spokes are
/// fetched lazily); a failed extension fails every one, so each of the last
/// two has a workspace of its own. The control is the package that names a
/// platform it lists: it fetches, and its target is the one the annotation
/// names.
///
/// The messages themselves are checked by `library_annotation_test.bzl`
/// (`library_override_error`) and `pub_settings_test.bzl`; what these cases
/// add is that the refusal reaches a user, through Bazel, as a failure.
@Tags(['e2e'])
library;

import 'package:test/test.dart';

import 'pub_inputs_fixture.dart';

String _plugin(String name, String platform) =>
    'name: $name\nversion: 1.0.0\nenvironment:\n  sdk: ^3.0.0\n'
    'flutter:\n  plugin:\n    platforms:\n      $platform:\n'
    '        pluginClass: P\n';

String _annotation(String package, String platform) =>
    'flutter_pub.annotation(package = "$package", '
    '${platform}_library = "//:replacement")';

void main() {
  group('a replacement of a library the package does not have', () {
    late PubInputsWorkspace ws;

    setUpAll(() async {
      ws = await PubInputsFixture(
        hosted: [
          HostedPackage(
            'overlaid',
            pubspec: _plugin('overlaid', 'linux'),
          ),
          HostedPackage('dart_only'),
          HostedPackage(
            'linux_only',
            pubspec: _plugin('linux_only', 'linux'),
          ),
          HostedPackage(
            'listed',
            pubspec: _plugin('listed', 'linux'),
          ),
        ],
        overlayRoots: ['//overlays:BUILD.bazel'],
        files: {
          'overlays/BUILD.bazel': '',
          'overlays/overlaid/BUILD.bazel.tpl':
              'filegroup(\n    name = "{PKG}",\n    srcs = [],\n{LICENSE}\n)\n',
        },
        annotationTags: [
          _annotation('overlaid', 'linux'),
          _annotation('dart_only', 'linux'),
          _annotation('linux_only', 'windows'),
          _annotation('listed', 'linux'),
        ],
      ).materialize();
    });

    test('of a package with a plugin overlay fails its fetch, naming the '
        'package and the attribute', () async {
      final result = await ws.loadSpoke('overlaid');
      expect(result.succeeded, isFalse, reason: '$result');
      expect(
        result.output,
        contains('package = "overlaid"'),
        reason: '$result',
      );
      expect(result.output, contains('linux_library'), reason: '$result');
      expect(result.output, contains('plugin overlay'), reason: '$result');
    });

    test('of a package that is not a plugin fails its fetch, naming the '
        'package and the attribute', () async {
      final result = await ws.loadSpoke('dart_only');
      expect(result.succeeded, isFalse, reason: '$result');
      expect(
        result.output,
        contains('package = "dart_only"'),
        reason: '$result',
      );
      expect(result.output, contains('linux_library'), reason: '$result');
      expect(
        result.output,
        contains('not a Flutter plugin'),
        reason: '$result',
      );
    });

    test('of a platform the pubspec does not list fails its fetch, naming '
        'the package, the attribute and the platforms it lists', () async {
      final result = await ws.loadSpoke('linux_only');
      expect(result.succeeded, isFalse, reason: '$result');
      expect(
        result.output,
        contains('package = "linux_only"'),
        reason: '$result',
      );
      expect(result.output, contains('windows_library'), reason: '$result');
      expect(result.output, contains('(linux)'), reason: '$result');
    });

    test('of a platform it lists fetches (the control)', () async {
      final result = await ws.loadSpoke('listed');
      expect(result.succeeded, isTrue, reason: '$result');
    });
  });

  group('android_library beside what adds to the generated library fails '
      'the extension, naming the package and both attributes', () {
    for (final (field, tag) in [
      (
        'android_deps',
        'android_deps = ["@rules_flutter_maven//:androidx_browser_browser"]',
      ),
      ('build_config_fields', 'build_config_fields = {"FLAG": "true"}'),
    ]) {
      test(field, () async {
        final ws = await PubInputsFixture(
          hosted: [
            HostedPackage('droid', pubspec: _plugin('droid', 'android')),
          ],
          annotationTags: [
            'flutter_pub.annotation(package = "droid", '
                'android_library = "//:replacement", $tag)',
          ],
        ).materialize();
        final result = await ws.loadSpoke('droid');
        expect(result.succeeded, isFalse, reason: '$result');
        expect(result.output, contains('package = "droid"'), reason: '$result');
        expect(result.output, contains('android_library'), reason: '$result');
        expect(result.output, contains('`$field`'), reason: '$result');
      });
    }
  });
}
