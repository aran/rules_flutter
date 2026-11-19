import 'package:test/test.dart';

import '../font_pins.dart';
import '../pinned_checksums.dart';

final _version = 'c' * 64;

String _deps(String entry) =>
    '''
deps = {
  'engine/src/flutter/third_party/other': {'dep_type': 'git'},

$entry
}

recursedeps = []
''';

final _entry =
    '''
  'engine/src/flutter/third_party/google_fonts_for_unit_tests': {
      'packages': [
        {
          'package': 'flutter/flutter_font_fallbacks',
          'version': '$_version'
        }
      ],
      'dep_type': 'cipd',
  }''';

void main() {
  group('fontFallbacksVersion', () {
    test('reads the version DEPS pins', () {
      expect(fontFallbacksVersion(_deps(_entry)), _version);
    });

    test('fails when DEPS has no entry, rather than pinning nothing', () {
      expect(
        () => fontFallbacksVersion(_deps('')),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('google_fonts_for_unit_tests'),
          ),
        ),
      );
    });

    test('fails when the entry is another package', () {
      expect(
        () => fontFallbacksVersion(
          _deps(_entry.replaceFirst('flutter_font_fallbacks', 'something')),
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('fails when the version is not a CIPD instance id', () {
      expect(
        () => fontFallbacksVersion(
          _deps(_entry.replaceFirst(_version, 'version:2@1')),
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('fails when the entry lists no package', () {
      expect(
        () => fontFallbacksVersion(
          _deps(
            "  'engine/src/flutter/third_party/google_fonts_for_unit_tests': {\n"
            "      'dep_type': 'cipd',\n  }",
          ),
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('URLs', () {
    test('the fallback fonts are the package at the DEPS version', () {
      expect(
        fontFallbacksUrl(_version),
        'https://chrome-infra-packages.appspot.com/dl/flutter/'
        'flutter_font_fallbacks/+/$_version',
      );
    });
  });

  group('pinnedField', () {
    final bzl =
        '''
FLUTTER_VERSIONS = {
    "3.1.0": struct(
        font_fallbacks_sha256 = "${'a' * 64}",
        font_fallbacks_version = "$_version",
    ),
    "3.2.0": struct(
        engine_revision = "def",
    ),
}
''';

    test('reads a field of the version', () {
      expect(pinnedField(bzl, '3.1.0', 'font_fallbacks_sha256'), 'a' * 64);
      expect(pinnedField(bzl, '3.1.0', 'font_fallbacks_version'), _version);
    });

    test('is null for a field the version lacks, or a version not listed', () {
      expect(pinnedField(bzl, '3.2.0', 'font_fallbacks_sha256'), isNull);
      expect(pinnedField(bzl, '9.9.9', 'font_fallbacks_sha256'), isNull);
    });
  });

  group('coverage of the engine\'s table', () {
    const table = """
const fallbackFonts = <NotoFont>[
  NotoFont('Noto Sans', 'notosans/v42/aaaa-bbbb_cc.woff2', _a),
  NotoFont('Noto Color Emoji', 'notocoloremoji/v39/Yq6P.0.woff2', _b),
  NotoFont('Noto Color Emoji', 'notocoloremoji/v39/Yq6P.0.woff2', _b),
];
// 'https://fonts.gstatic.com/s/' is no row, and 'roboto/v32/KFOm.woff2' is
""";

    test('reads each font path of the table once', () {
      expect(fontFallbackPaths(table), {
        'notosans/v42/aaaa-bbbb_cc.woff2',
        'notocoloremoji/v39/Yq6P.0.woff2',
        'roboto/v32/KFOm.woff2',
      });
    });

    test('fails on a table with no font, rather than pass every package', () {
      expect(
        () => fontFallbackPaths('const fallbackFonts = <NotoFont>[];'),
        throwsA(isA<FormatException>()),
      );
    });

    test('names the fonts a zip lacks, in order', () {
      final wanted = fontFallbackPaths(table);
      expect(
        missingFromZip(wanted, [
          'LICENSE.txt',
          'notosans/v42/aaaa-bbbb_cc.woff2',
        ]),
        ['notocoloremoji/v39/Yq6P.0.woff2', 'roboto/v32/KFOm.woff2'],
      );
    });

    test('is empty for a zip that has them all, and more', () {
      expect(
        missingFromZip(fontFallbackPaths(table), [
          'x/y.txt',
          'notosans/v42/aaaa-bbbb_cc.woff2',
          'notocoloremoji/v39/Yq6P.0.woff2',
          'roboto/v32/KFOm.woff2',
        ]),
        isEmpty,
      );
    });
  });
}
