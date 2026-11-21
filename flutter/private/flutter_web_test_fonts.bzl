"""The fonts a web integration test serves itself, as a target of its program.

Flutter's web engine registers Roboto, the Material text font, from Google's
font CDN whenever the app's FontManifest has no `Roboto` family, and fetches a
Noto fallback font from the CDN whenever text needs a glyph no loaded font
covers. Flutter's own web engine tests avoid both
(`web_ui/dev/steps/copy_artifacts_step.dart`), and so does a web integration
test with `use_local_fonts`:

- **Roboto** is a font of the test's program, a `Roboto` family of the
  FontManifest, so the engine never asks for it. It is the Roboto of the
  release's Material fonts archive, pinned with the fallback fonts
  (`flutter_web_test_fonts_repo.bzl`). It yields to a `Roboto` family of the app's own, which is then the one the
  program has.
- **The fallback fonts** are served from the test's runfiles by the test's
  server, at `fallback_fonts/` under the page, which the engine is told to
  fetch them from (`fontFallbackBaseUrl` of the loader's `config`). They are not
  copied into the bundle: 36 MB for every test would be a copy for each.

The target is a dep of the test's program. The web bundle built from that
program reads the fonts off its deps and passes them on as
`FlutterWebTestFontsInfo`: what the bundle's loader is told, and what the test
rule serves, are the same fact, from one place, so a page can't be pointed at
fonts nothing mounts. The target is `testonly`: no app of production code
depends on it.

Every SDK serves the fonts of a release. A request the server cannot answer
from them (an engine whose fallback table differs from the release's) fails the
test that made it, naming the path (`tools/dev_tool/lib/web_module_server.dart`).
"""

load("@rules_dart//dart:utils.bzl", "dart_info_no_package", "non_dart_transition", "runfiles_path")
load("//flutter/private:flutter_info.bzl", "flutter_info")
load("//flutter/private:flutter_web_test_fonts_repo.bzl", "FALLBACK_FONTS_DIR")

visibility("//flutter/...")

# Where the page asks for the fallback fonts, and so where the server answers:
# a relative URL, resolved against the page's `<base href>`, the one the
# bundle is served under.
FALLBACK_FONTS_URL = "fallback_fonts/"

# Where Roboto is in the program's asset bundle. Not `fonts/Roboto-Regular.ttf`,
# which an app that ships its own Roboto very likely has too.
_ROBOTO_ASSET = "fonts/rules_flutter/Roboto-Regular.ttf"

FlutterWebTestFontsInfo = provider(
    doc = "What a web integration test serves in place of Google's font CDN.",
    fields = {
        "fallback_base_url": "string: the `fontFallbackBaseUrl` the page's loader is given, relative to the page.",
        "fallback_dir": "string: the runfiles path of the directory served at `fallback_base_url`.",
        "fallback_file": "string: the runfiles path of one font in that directory, which a runfiles manifest (no tree) resolves where it can't the directory.",
        "fallback_files": "depset of File: the fonts in that directory.",
    },
)

def _flutter_web_test_fonts_impl(ctx):
    fallbacks = ctx.files.fallback_fonts
    roboto = ctx.file.roboto
    if not fallbacks:
        fail("%s: `fallback_fonts` (%s) has no fonts, and the test's server serves the fonts the engine falls back to from them." % (ctx.label, ctx.attr.fallback_fonts.label))

    # The directory the fallback fonts are in, from the path of one: the
    # runfiles tree holds each file, and the server serves the directory. The
    # last such directory of the path, since the path above it is the
    # repository's and below it the engine's own font paths.
    marker = "/" + FALLBACK_FONTS_DIR + "/"
    path = runfiles_path(fallbacks[0], ctx.workspace_name)
    cut = path.rfind(marker)
    if cut < 0:
        fail("%s: %s is not under %s/, where the fallback fonts are." % (ctx.label, path, FALLBACK_FONTS_DIR))
    fallback_dir = path[:cut + len(marker) - 1]

    contribution = struct(
        package_name = "",
        package_root = None,
        family = "Roboto",
        fonts = (struct(
            asset_path = _ROBOTO_ASSET,
            of_other_package = False,
            file = roboto,
            weight = None,
            style = None,
        ),),
        # A `Roboto` family of the program's own is the program's, and this one
        # is not bundled beside it.
        yields = True,
    )
    return [
        DefaultInfo(files = depset([roboto])),
        # A DartInfo so the program can list this target in its `deps`; it
        # records no package, so there is no Dart code in it.
        dart_info_no_package(),
        flutter_info(pub_fonts = [contribution]),
        FlutterWebTestFontsInfo(
            fallback_base_url = FALLBACK_FONTS_URL,
            fallback_dir = fallback_dir,
            fallback_file = path,
            fallback_files = depset(fallbacks),
        ),
    ]

flutter_web_test_fonts = rule(
    implementation = _flutter_web_test_fonts_impl,
    # Fonts and no Dart: the same under every web compiler.
    cfg = non_dart_transition,
    attrs = {
        "fallback_fonts": attr.label(
            doc = "The Noto fallback fonts, under `fallback_fonts/` and the paths the engine requests them by (`@flutter_web_test_fonts//:fallback_fonts`).",
            allow_files = True,
            mandatory = True,
        ),
        "roboto": attr.label(
            doc = "The `Roboto-Regular.ttf` the program bundles (`@flutter_web_test_fonts//:roboto`).",
            allow_single_file = True,
            mandatory = True,
        ),
    },
    doc = "The fonts a web integration test serves in place of Google's font CDN: Roboto, as a font of the test's program, and the Noto fallback fonts, for the test's server to serve. List it in the program's `deps`; the web bundle built from the program passes it on as `FlutterWebTestFontsInfo`, which the test rule reads.",
)

def served_web_test_fonts(label, deps, has_own_bootstrap):
    """The fonts a web bundle's program serves itself, from the `deps` it lists.

    Args:
        label: The bundle's label, for the message.
        deps: The targets of the bundle's program's `deps`.
        has_own_bootstrap: Whether the bundle supplies its own `bootstrap_js`.

    Returns:
        The `FlutterWebTestFontsInfo` to tell the loader and pass on, or None
        when the program lists no fonts that are served (the loader's default is
        the CDN).
    """
    infos = {
        info.fallback_dir: info
        for info in [dep[FlutterWebTestFontsInfo] for dep in deps if FlutterWebTestFontsInfo in dep]
    }
    if not infos:
        return None
    if len(infos) > 1:
        fail("%s: its program lists fonts to serve from %d directories (%s), and the page has one place to fetch them from." % (label, len(infos), ", ".join(sorted(infos.keys()))))
    if has_own_bootstrap:
        fail((
            "%s: its program serves fonts of its own (a web integration test's `use_local_fonts`), and " +
            "the loader is told where to fetch them in the generated flutter_bootstrap.js. This target supplies " +
            "its own `bootstrap_js`, which calls `_flutter.loader.load` itself: set `use_local_fonts = False` " +
            "on the test (or leave `web_fonts` out of the program's deps)."
        ) % label)
    return infos.values()[0]
