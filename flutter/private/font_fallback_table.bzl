"""Reads the table of fallback fonts a Flutter web engine requests.

The table is the engine source's `lib/web_ui/lib/src/engine/font_fallback_data.dart`.
Each font in it is a path the engine requests the font by, relative to its
`fontFallbackBaseUrl` (`notosans/v42/<file>.woff2`), and the same path in the
CIPD package `flutter/flutter_font_fallbacks` that `gclient sync` lays out
under `third_party/google_fonts_for_unit_tests`.
"""

visibility("//flutter/...")

# The table, relative to the engine source's `flutter` directory.
FONT_FALLBACK_TABLE = "lib/web_ui/lib/src/engine/font_fallback_data.dart"

_FAMILY_CHARS = "abcdefghijklmnopqrstuvwxyz0123456789_"

def _is_font_path(text):
    """Whether `text` is a font path: `<family>/v<digits>/<file>.woff2`, as `fontFallbackPaths` of tools/update_flutter_version reads it."""
    parts = text.split("/")
    if len(parts) != 3:
        return False
    family, version, file = parts
    if not family or [c for c in family.elems() if c not in _FAMILY_CHARS]:
        return False
    if not version.startswith("v") or not version[1:].isdigit():
        return False
    if not file.endswith(".woff2") or len(file) == len(".woff2"):
        return False
    return not [c for c in file.elems() if c.isspace() or c == "'"]

def fallback_font_paths(table):
    """The font paths the table of fallback fonts names, sorted.

    Args:
        table: The text of `font_fallback_data.dart`.

    Returns:
        The paths of its single-quoted strings that are font paths, each once.
    """
    return sorted({part: True for part in table.split("'") if _is_font_path(part)}.keys())
