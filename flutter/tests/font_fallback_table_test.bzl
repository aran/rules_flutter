"""Unit tests for reading the web engine's table of fallback fonts."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:font_fallback_table.bzl", "fallback_font_paths")

def _paths_test_impl(ctx):
    env = unittest.begin(ctx)

    # The shape of font_fallback_data.dart: each font a constructor call with
    # its family and its path, among comments that may hold an apostrophe.
    table = """
// The engine's table of fallback fonts. Don't edit: it's generated.
final List<NotoFont> fallbackFonts = <NotoFont>[
  NotoFont(
    'Noto Color Emoji 0',
    'notocoloremoji/v39/Yq6P-KqIXTD0t4D9z1ESnKM3-HpFabsE4tq3luCC7p-aXxcn.0.woff2',
  ),
  NotoFont('Noto Sans', 'notosans/v42/o-0IIpQlx3QUlC5A4PNr4ARPQ_mu72BiBLE.woff2'),
  // A path twice is one font.
  NotoFont('Noto Sans', 'notosans/v42/o-0IIpQlx3QUlC5A4PNr4ARPQ_mu72BiBLE.woff2'),
  NotoFont('Noto Sans Symbols 2', 'notosanssymbols2/v24/I_uyMoGduATTei9eI8daxVHDyfisHr71-jrBWXPM4Q.woff2'),
];
"""
    asserts.equals(env, [
        "notocoloremoji/v39/Yq6P-KqIXTD0t4D9z1ESnKM3-HpFabsE4tq3luCC7p-aXxcn.0.woff2",
        "notosans/v42/o-0IIpQlx3QUlC5A4PNr4ARPQ_mu72BiBLE.woff2",
        "notosanssymbols2/v24/I_uyMoGduATTei9eI8daxVHDyfisHr71-jrBWXPM4Q.woff2",
    ], fallback_font_paths(table))

    # Strings that are not font paths: a family, another extension, a path of
    # another depth, a version that is not one, a file with a space.
    asserts.equals(env, [], fallback_font_paths(
        "'Noto Sans' 'notosans/v42/a.ttf' 'notosans/a.woff2' 'a/notosans/v42/a.woff2' " +
        "'notosans/42/a.woff2' 'notosans/vx/a.woff2' 'NotoSans/v42/a.woff2' 'notosans/v42/a b.woff2' " +
        "'notosans/v42/.woff2'",
    ))

    # A table of another shape names no font, which the caller reports.
    asserts.equals(env, [], fallback_font_paths(""))
    return unittest.end(env)

_paths_test = unittest.make(_paths_test_impl)

def font_fallback_table_test_suite(name):
    unittest.suite(name, _paths_test)
