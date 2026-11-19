/// The fallback fonts a web integration test serves in place of Google's font
/// CDN, as versions.bzl pins them per Flutter release.
///
/// They are what Flutter's own web engine tests use
/// (`web_ui/dev/steps/copy_artifacts_step.dart`): the Noto fonts, the CIPD
/// package `flutter/flutter_font_fallbacks` at the version the release's `DEPS`
/// pins under `engine/src/flutter/third_party/google_fonts_for_unit_tests`.
/// Roboto is the one in the release's Material fonts archive, which
/// versions.bzl pins already.
library;

/// Where flutter/flutter keeps the table of fallback fonts the web engine
/// requests.
const fontFallbackDataPath =
    'engine/src/flutter/lib/web_ui/lib/src/engine/font_fallback_data.dart';

/// The URL of the fallback fonts' zip at CIPD [version]. The same as
/// `font_fallbacks_url` in flutter/private/artifact_urls.bzl.
String fontFallbacksUrl(String version) =>
    'https://chrome-infra-packages.appspot.com/dl/flutter/flutter_font_fallbacks/+/$version';

/// The CIPD version of `flutter/flutter_font_fallbacks` that [deps], the text
/// of a release's `DEPS` file, pins for the engine's web tests.
///
/// Throws a [FormatException] when `DEPS` has no such entry, or the entry
/// names another package or no version: pinning nothing would leave a release
/// whose web integration tests quietly fetch their fonts from the CDN again.
String fontFallbacksVersion(String deps) {
  const key = 'engine/src/flutter/third_party/google_fonts_for_unit_tests';
  final entry = RegExp(
    '\'${RegExp.escape(key)}\'\\s*:\\s*\\{(.*?)\\n\\s*\\}',
    dotAll: true,
  ).firstMatch(deps);
  if (entry == null) {
    throw FormatException('DEPS has no entry for $key');
  }
  final packages = RegExp(
    r"'package'\s*:\s*'([^']*)'\s*,\s*'version'\s*:\s*'([^']*)'",
  ).allMatches(entry.group(1)!).toList();
  if (packages.length != 1) {
    throw FormatException(
      'the $key entry of DEPS lists ${packages.length} packages, not one',
    );
  }
  final package = packages.single.group(1);
  if (package != 'flutter/flutter_font_fallbacks') {
    throw FormatException(
      'the $key entry of DEPS is the package $package, '
      'not flutter/flutter_font_fallbacks',
    );
  }
  final version = packages.single.group(2)!;
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(version)) {
    throw FormatException(
      'the $key entry of DEPS has the version "$version", which is not a '
      'CIPD instance id (64 hex characters)',
    );
  }
  return version;
}

/// The font paths (`notosans/v42/<file>.woff2`) that [fallbackData], the text
/// of a release's `font_fallback_data.dart`, has the engine request.
///
/// Throws a [FormatException] when there are none: a table read as empty would
/// make every package pass the coverage check.
Set<String> fontFallbackPaths(String fallbackData) {
  final paths = {
    for (final m in RegExp(
      r"'([a-z0-9_]+/v\d+/[^'/\s]+\.woff2)'",
    ).allMatches(fallbackData))
      m.group(1)!,
  };
  if (paths.isEmpty) {
    throw const FormatException(
      'font_fallback_data.dart names no font path, so the table changed shape',
    );
  }
  return paths;
}

/// The paths of [wanted] that [entries], the names in the fonts zip, lack, in
/// order.
///
/// A web integration test whose engine asks for a font the package lacks gets a
/// 404 and a box in place of the glyph, so the updater refuses the pin.
List<String> missingFromZip(Set<String> wanted, Iterable<String> entries) {
  final have = entries.toSet();
  return [
    for (final path in (wanted.toList()..sort()))
      if (!have.contains(path)) path,
  ];
}
