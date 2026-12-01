"""The `pub` extension's `flutter_pub.annotation` tags, which only the root module may use.

Its `flutter_pub.settings` and ignored hooks are read by rules_dart's
`root_only_settings`, as rules_dart's `pub` reads its own.
"""

visibility("//flutter/...")

# The platforms whose native library a `flutter_pub.annotation` may replace,
# each by the attribute `<platform>_library`.
LIBRARY_PLATFORMS = ["android", "ios", "linux", "macos", "windows"]

def root_annotations(modules, maven_prefix):
    """The root's `flutter_pub.annotation` tags, by package, refusing any from another module.

    An annotation adds to one package's generated targets what its own build
    files cannot say, so it is the root's: it changes what the whole build
    links. Pure, so a unit test reads the error.

    Args:
      modules: The extension's modules (`module_ctx.modules`).
      maven_prefix: How `str()` of a label of `@rules_flutter_maven` starts
        (`@@<repo>//:`); an `android_deps` label must start with it.

    Returns:
      `struct(by_package, error)`: the annotation fields by package name (a
      dict of `android_deps`, a list of label strings,
      `build_config_fields`, field name to Java expression, and `libraries`,
      platform to the label string of the library that replaces the
      generated one there), and the message
      refusing the statements, None when there is none.
    """
    by_package = {}
    for mod in modules:
        if not mod.tags.annotation:
            continue
        if not mod.is_root:
            return struct(by_package = {}, error = (
                "Module `%s` uses `flutter_pub.annotation`, which only the root module may use: " +
                "what a package is built with is the root's to decide. Remove it from that module."
            ) % mod.name)
        for tag in mod.tags.annotation:
            if tag.package in by_package:
                return struct(by_package = {}, error = (
                    "The root module annotates the package `%s` more than once; " +
                    "state all its fields in one `flutter_pub.annotation`."
                ) % tag.package)
            android_deps = [str(label) for label in tag.android_deps]
            for dep in android_deps:
                if not dep.startswith(maven_prefix):
                    return struct(by_package = {}, error = (
                        "`flutter_pub.annotation(package = \"%s\")` names `%s` in " +
                        "`android_deps`, which is not an artifact of `@rules_flutter_maven`. " +
                        "Write `\"@rules_flutter_maven//:<artifact target>\"`."
                    ) % (tag.package, dep))
            libraries = {}
            for platform in LIBRARY_PLATFORMS:
                label = getattr(tag, platform + "_library", None)
                if label != None:
                    libraries[platform] = str(label)
            if "android" in libraries and (android_deps or tag.build_config_fields):
                return struct(by_package = {}, error = (
                    "`flutter_pub.annotation(package = \"{pkg}\")` gives `android_library` and " +
                    "`{field}`. `{field}` adds to the Android library rules_flutter generates, and " +
                    "`android_library` replaces that library. Give the replacement what it needs " +
                    "itself, and drop `{field}`."
                ).format(pkg = tag.package, field = "android_deps" if android_deps else "build_config_fields"))
            by_package[tag.package] = {
                "android_deps": android_deps,
                "build_config_fields": dict(tag.build_config_fields),
                "libraries": libraries,
            }
    return struct(by_package = by_package, error = None)

def unknown_annotation(by_package, known):
    """The message for an annotation naming a package no lock has, or None.

    Args:
      by_package: The `by_package` of `root_annotations`.
      known: The names of the packages the locks list.

    Returns:
      The message naming the first unknown package, or None.
    """
    for package in sorted(by_package.keys()):
        if package not in known:
            return (
                "`flutter_pub.annotation(package = \"%s\")` names a package that no " +
                "`flutter_pub.from_lock` lock lists. Check the name, or remove the annotation."
            ) % package
    return None
