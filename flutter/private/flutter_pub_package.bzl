"""flutter_pub_package — the `flutter pub get` analog for a single hosted
Flutter pub.dev package, a git package at its locked commit, a `path` package
named in `build_from_pubspec`, or a Flutter SDK package built from the pinned
Flutter source.

For each such package in a Flutter app's pubspec.lock this rule:
  1. Names the package's files, which a repository of their own holds
     (`files`), by label, linking none of them: a hosted package's archive, checked against `pubspec.lock`'s
     digest, as rules_dart's `pub_archive_files` fetches it for its own
     `pub_lock_package`; a git package (`source: git`) at the lock's
     `resolved-ref`, laid out as pub lays it out, by rules_dart's
     `pub_git_files`; a Flutter SDK package (`sdk: flutter` in the lock:
     `flutter_test`, `integration_test`, `flutter_driver`, ...) as
     `packages/<name>` of the toolchain's pinned Flutter source tarball, by
     `flutter_source_packages`. Kept apart, the files are stored once in Bazel's
     repository cache however often the Starlark generating the build
     changes, and this repository, which reads only them and its attributes,
     is taken from the cache too (`_repo_metadata`). A glob cannot reach
     across repositories, so each file the build names is listed from the
     files repository's tree, which is watched. A `path` package (`lock` set)
     is its directory, linked (`fetch_local_package`), and a package of a
     framework source (`framework_json`) its directory there; an overlay,
     which names the package's files by path, has them linked too. Everything
     after this step is the same.
  2. Reads the package's pubspec.yaml, as pub does (rules_dart's `read_pubspec`).
  3. Projects `flutter.plugin.platforms` via `flutter_plugin_block`.
  4. Finds each Apple platform's library: the plugin's `Package.swift`
     (`<platform>/<pkg>/`, or `darwin/<pkg>/` with `sharedDarwinSource`), or
     without one its CocoaPods source layout (shared-darwin
     `darwin/Classes/`, legacy `<platform>/Classes/`). The plugin's Apple
     repository (`apple_plugin_repo.bzl`) builds those libraries.
  5. Branches on what the pubspec declares:
       - Nothing of Flutter's → emit rules_dart's `pub_package_member`.
         Pure-Dart pub packages reach consumers exactly as they do under
         `pub.pub()`.
       - A `flutter.plugin` block, or fonts, assets, shaders or
         `uses-material-design` → emit a `flutter_pub_member`, a plugin when
         the block is there, with a `flutter_plugin_platform` for each of
         `flutter.plugin.platforms.<plat>`, holding its registration and its
         native library: for iOS and macOS, `<pkg>_apple_<plat>` of the
         plugin's Apple repository.
  6. Records the names the pubspec depends on, and the kind of member this is
     (`flutter_pub_index.bzl`), for the package's library repository.

This repository is the package's *source*: its files and the facts it states
about itself. Its *library*, the target other packages depend on, is made by
`flutter_pub_library_repo` over the members of the package's dependency cycle,
which is why a member has no dependencies of its own.

This is the rules_flutter sibling of rules_dart's `pub_lock_package`. The two
rules never run for the same package: `flutter_pub.from_lock()` always invokes
this one for hosted pub packages; `pub.pub()` (in non-Flutter modules) keeps
using `pub_lock_package`. Both build over the files rules_dart's
`pub_archive_files` fetches, so one package version is the same tree whichever
rule asks for it.
"""

load("@rules_dart//dart/pub:pub_graph.bzl", "PUBSPEC_DEPENDENCIES", "write_pubspec_dependencies")
load("@rules_dart//dart/pub:pub_lock_package.bzl", "classify_pub_hooks", "find_pub_license_file", "link_pub_files", "link_pub_path", "make_pub_member_build_content", "pub_files_fetched", "pub_lock_path_directory", "pub_lock_path_source", "pub_package_identity")
load("@rules_dart//dart/pub:pubspec.bzl", "read_pubspec")
load("//flutter/private:android_build_config.bzl", "parse_gradle_build_config_fields", "unknown_build_config_message", "unread_build_config_message")
load("//flutter/private:android_plugin_jvm_target.bzl", "AGP_DEFAULT_JVM_LEVEL", "kotlinc_jvm_target", "parse_gradle_jvm_level", "unread_jvm_level_message", "unsupported_jvm_level_message")
load("//flutter/private:android_plugin_maven.bzl", "MAVEN_DEPS_FILE", "parse_gradle_maven_dependencies")
load("//flutter/private:apple_plugin_repo.bzl", "APPLE_PLUGIN_FILE", "apple_library_label")
load("//flutter/private:asset_variants.bzl", "variant_scale")
load("//flutter/private:cmake_link_libraries.bzl", "parse_cmake_link_libraries")
load("//flutter/private:constants.bzl", "PLUGIN_PLATFORMS")
load("//flutter/private:failing_targets.bzl", "FAILING_TARGETS_LOAD", "failing_targets", "write_failing_build")
load("//flutter/private:flutter_pub_index.bzl", "MEMBER_DART", "MEMBER_FILE", "MEMBER_FLUTTER", "MEMBER_OVERLAY", "MEMBER_STUB", "library_label", "owner_prefix", "package_root_file", "read_index", "source_file", "source_repo")
load("//flutter/private:flutter_pubspec.bzl", "flutter_assets_block", "flutter_licenses_block", "flutter_manifest_errors", "flutter_plugin_block")
load("//flutter/private:framework_source.bzl", "NEVER_LINKED", "dependency_constraint_message", "link_framework_package", "locked_versions", "unusable_message")
load("//flutter/private:gradle_script.bzl", "gradle_applied_scripts", "gradle_statements", "parse_gradle_properties")
load("//flutter/private:swiftpm_manifest.bzl", "find_manifest_computations", "find_swiftpm_build_settings", "find_unsupported_swiftpm_dependencies")
load(
    "//flutter/private:unbuilt_native_code.bzl",
    "PLATFORM_NAMES",
    "cmake_native_build",
    "ffi_plugin_native_build",
    "gradle_native_build",
    "podspec_dropped_fields",
    "podspec_dropped_fields_message",
    "podspec_native_build",
    "replace_library_hint",
    "unbuilt_native_code_message",
)

visibility("//flutter/...")

# The Apple source extensions of a plugin's CocoaPods layout.
_APPLE_SRC_EXTENSIONS = ("swift", "m", "mm", "h")

# C/C++ source extensions for Linux/Windows plugin libraries.
_DESKTOP_SRC_EXTENSIONS = ("cc", "cpp", "c", "h", "hh", "hpp")

# Kotlin/Java source extensions for Android plugin libraries.
_ANDROID_SRC_EXTENSIONS = ("kt", "java")

# The extensions of the files a shader may `#include`, and of shaders.
_SHADER_SOURCE_EXTENSIONS = (".glsl", ".frag", ".vert")

# What this repository writes at its root, besides Bazel's own files, and the
# one directory it writes in, `android/`. None of them is linked from the
# package's files: a write through a link would land in the files repository,
# which every repository linking it shares, or in the user's checkout (a
# `path` package, a framework source).
_WRITTEN = [
    MEMBER_FILE,
    APPLE_PLUGIN_FILE,
    MAVEN_DEPS_FILE,
    PUBSPEC_DEPENDENCIES,
    "android",
]

# The most directories a package's walk visits: a link to an ancestor would
# otherwise walk for ever.
_MAX_WALK = 100000

def _package_files(package, root, label_prefix, android_prefix, local):
    """A package's files, which the repository reads and its BUILD files name.

    Args:
        package: The package's name, for messages.
        root: The `path` of the package's root.
        label_prefix: What a path in the package is prefixed with to name it
            in the repository's root BUILD file.
        android_prefix: What a path below `android/` is prefixed with, once
            `android/` is stripped, to name it in `android/BUILD.bazel`; None
            when it keeps `android/` and takes `label_prefix`.
        local: Whether the files are a local package's, linked into this
            repository, rather than a files repository's.

    Returns:
        `struct(root, local, member_files, path, label, android_label,
        files_under, unnameable)`. `member_files` is the `files` rules_dart's
        `make_pub_member_build_content` takes: `label_prefix`, or "" for
        a local package.
        `path(rel)` is the `path` of `rel`; `label(rel)` its label in the root
        BUILD file, `android_label(rel)` in `android/BUILD.bazel`;
        `files_under(rel, extensions, exclude, named)` the paths of the files
        below `rel`, sorted, with one of `extensions` (any, when None),
        leaving out those below a directory of `exclude`; `named` says the
        BUILD files will name them. As a glob does, the walk does
        not enter a directory with a BUILD file of its own. `unnameable()`
        says why each file it listed cannot be a label
        (`_file_name_problem`), naming the package and the file.
    """

    unnameable = []

    def path(rel):
        return root if rel in ("", ".") else root.get_child(rel)

    def label(rel):
        return label_prefix + rel

    def android_label(rel):
        if android_prefix == None:
            return label(rel)
        return android_prefix + rel.removeprefix("android/")

    def files_under(rel, extensions = None, exclude = [], named = True):
        top = path(rel)
        if not top.exists or not top.is_dir:
            return []
        found = []
        pending = [(top, rel)]
        for _ in range(_MAX_WALK):
            if not pending:
                return sorted(found)
            directory, directory_rel = pending.pop()
            children = directory.readdir()
            if directory_rel != rel and [c for c in children if c.basename in ("BUILD", "BUILD.bazel")]:
                continue
            for child in children:
                child_rel = directory_rel + "/" + child.basename if directory_rel else child.basename
                if child.is_dir:
                    if child_rel not in exclude:
                        pending.append((child, child_rel))
                elif extensions == None or child.basename.rsplit(".", 1)[-1] in extensions:
                    problem = _file_name_problem(child_rel) if named else ""
                    if problem:
                        unnameable.append("package {}: its file {} {}, so rules_flutter cannot put it in the package's BUILD file.".format(package, repr(child_rel), problem))
                    found.append(child_rel)
        fail("{}: walked {} directories below {} without reaching the end; does a link lead to an ancestor?".format(root, _MAX_WALK, rel or "the package root"))

    return struct(
        root = root,
        local = local,
        member_files = "" if local else label_prefix,
        path = path,
        label = label,
        android_label = android_label,
        files_under = files_under,
        unnameable = lambda: list(unnameable),
    )

def _has_files_under(pkg, relative_path, extensions = None):
    """Whether the package has a file below `relative_path`, with one of `extensions` (any when None)."""
    return bool(pkg.files_under(relative_path, extensions, named = False))

def _detect_apple_source_dirs(pkg, package_name, platform, shared_darwin_source):
    """List Apple source directory globs for the given platform.

    Returns the relative-to-package-root directories that contain Apple
    sources for `platform`. Empty list when no sources are detected.
    """
    candidates = []

    # Modern SwiftPM layout: <platform>/<pkg>/Sources/<pkg>/...
    swiftpm_dir = "{plat}/{pkg}/Sources/{pkg}".format(plat = platform, pkg = package_name)
    if _has_files_under(pkg, swiftpm_dir, _APPLE_SRC_EXTENSIONS):
        candidates.append(swiftpm_dir)

    # Shared darwin source layout: darwin/Classes/...
    if shared_darwin_source:
        darwin_dir = "darwin/Classes"
        if _has_files_under(pkg, darwin_dir, _APPLE_SRC_EXTENSIONS):
            candidates.append(darwin_dir)

        # Legacy darwin SwiftPM (older path_provider_foundation versions).
        darwin_swiftpm_dir = "darwin/{pkg}/Sources/{pkg}".format(pkg = package_name)
        if _has_files_under(pkg, darwin_swiftpm_dir, _APPLE_SRC_EXTENSIONS):
            candidates.append(darwin_swiftpm_dir)

    # Legacy split layout: <platform>/Classes/...
    legacy_dir = "{plat}/Classes".format(plat = platform)
    if _has_files_under(pkg, legacy_dir, _APPLE_SRC_EXTENSIONS):
        candidates.append(legacy_dir)

    return candidates

def _apple_manifests(ctx, pkg, platform, shared_darwin_source):
    """The `Package.swift` files of a plugin's Apple side for `platform`.

    Each `<platform>/<dir>/Package.swift`, and `darwin/<dir>/` for a shared
    darwin plugin.

    Args:
        ctx: The repository context.
        pkg: The plugin's files (`_package_files`).
        platform: `"macos"` or `"ios"`.
        shared_darwin_source: Whether the plugin's pubspec sets
            `sharedDarwinSource` for `platform`.

    Returns:
        A list of structs with `path` (relative to the plugin's root),
        `dir` (the directory holding it) and `content`.
    """
    manifests = []
    roots = [platform] + (["darwin"] if shared_darwin_source else [])
    for root in roots:
        root_path = pkg.path(root)
        if not root_path.exists:
            continue
        for entry in root_path.readdir():
            manifest = entry.get_child("Package.swift")
            if not entry.is_dir or not manifest.exists:
                continue
            directory = "%s/%s" % (root, entry.basename)
            manifests.append(struct(
                path = directory + "/Package.swift",
                dir = directory,
                content = ctx.read(manifest),
            ))
    return manifests

def _apple_manifest_dir(ctx, pkg, platform, shared_darwin_source):
    """The directory of the plugin's `Package.swift` for `platform`, or "".

    As Flutter looks for it: `<platform>/<plugin>/`, or `darwin/<plugin>/`
    when the pubspec sets `sharedDarwinSource`.
    """
    directory = "{}/{}".format("darwin" if shared_darwin_source else platform, ctx.attr.package_name)
    return directory if pkg.path(directory + "/Package.swift").exists else ""

def _builds_apple_library(ctx, pkg, platform, info):
    """Whether Flutter builds the plugin's `platform` code into the app.

    A plugin class's code is compiled with the app, and so is an FFI plugin's
    Swift package: Flutter links every plugin's package, and Dart finds its
    symbols in the process.
    """
    if info.get("pluginClass", ""):
        return True
    shared_darwin = info.get("sharedDarwinSource", False) == True
    return info.get("ffiPlugin", False) == True and bool(_apple_manifest_dir(ctx, pkg, platform, shared_darwin))

def _swiftpm_path_dependencies_message(package_name, platform, manifests):
    """Why a plugin's SwiftPM package cannot be built, when it depends on a directory outside the plugin, or "".

    A remote package is the root module's to declare
    (`swift_packages.bzl`), and the Flutter framework and sibling plugins
    from the build, but nothing supplies another directory.

    Args:
        package_name: The plugin's package name, for the message.
        platform: `"macos"` or `"ios"`, for the message.
        manifests: The plugin's manifests for `platform` (`_apple_manifests`).

    Returns:
        The message the platform's library fails with, or "".
    """
    for manifest in manifests:
        unsupported = [
            d
            for d in find_unsupported_swiftpm_dependencies(manifest.content, manifest.dir)
            if d.startswith("path ")
        ]
        if unsupported:
            return ((
                "package:{pkg} ({plat}) declares Swift package dependencies in " +
                "{manifest} on directories outside the plugin, which nothing in " +
                "the build supplies:\n" +
                "{deps}\n" +
                "{hint}"
            ).format(
                hint = replace_library_hint(package_name, platform),
                pkg = package_name,
                plat = platform,
                manifest = manifest.path,
                deps = "\n".join(["  - " + d for d in unsupported]),
            ))
    return ""

def _detect_apple_include_dirs(pkg, source_dirs, package_name):
    """Collect SwiftPM-canonical public-header directories for the given Apple sources.

    SwiftPM's `publicHeadersPath: "include"` (the default) places public
    headers at `Sources/<Target>/include/[<Module>/]Foo.h` and adds the
    `include` directory to the lib's own header search path. Plugins
    relying on this convention `#import "Foo.h"` (bare basename) from
    sibling `.m` files; without an explicit `-I` flag clang can't find
    the header. Mirror SwiftPM by adding both `include` and the
    `include/<pkg>` nested subdirectory (when present) — covers
    headers placed directly under `include/` and the more common
    umbrella-style layout.
    """
    include_dirs = []
    for src_dir in source_dirs:
        include_root = src_dir + "/include"
        include_root_path = pkg.path(include_root)
        if include_root_path.exists:
            include_dirs.append(include_root)
            nested = include_root + "/" + package_name
            if pkg.path(nested).exists:
                include_dirs.append(nested)
    return include_dirs

def _detect_apple_privacy_manifests(pkg, source_dirs):
    """Find each plugin source dir's `PrivacyInfo.xcprivacy` file.

    Apple requires every framework to ship a privacy manifest since
    iOS 17.4 / macOS 14.4; App Store submission walks the bundle for
    `*.xcprivacy` files and aggregates them into the app's privacy
    report. CocoaPods/SwiftPM bundle them automatically as framework
    resources; we mirror by collecting them here and threading them
    through to `flutter_apple_plugin_library`'s `privacy_manifests`
    attr (which forwards to the inner objc/swift_library `data`).

    Two layouts occur in real plugins:

    * **Pattern A** (e.g. `package_info_plus`, `share_plus`):
      `<source_dir>/PrivacyInfo.xcprivacy`.
    * **Pattern B** (e.g. `path_provider_foundation`, `record_ios`,
      `webview_flutter_wkwebview`):
      `<source_dir>/Resources/PrivacyInfo.xcprivacy`.

    Returns a sorted, deduplicated list of relative paths.
    """
    manifests = {}
    for src_dir in source_dirs:
        for relpath in (
            src_dir + "/PrivacyInfo.xcprivacy",
            src_dir + "/Resources/PrivacyInfo.xcprivacy",
        ):
            if pkg.path(relpath).exists:
                manifests[relpath] = True
    return sorted(manifests.keys())

def _detect_desktop_source_dir(pkg, platform):
    """Return the Linux/Windows source dir if it contains C/C++ files.

    Pub plugins put Linux sources at `linux/` and Windows sources at
    `windows/`. We surface a single source dir per platform (the
    plugin's own conventions); subdirectories like `linux/include/` are
    swept by `_desktop_sources`.
    """
    if _has_files_under(pkg, platform, _DESKTOP_SRC_EXTENSIONS):
        return platform
    return ""

def _read_desktop_link_libraries(ctx, pkg, platform):
    """Parse the system libraries the plugin's `<platform>/CMakeLists.txt` links.

    Returns the result of `parse_cmake_link_libraries`: linker flags and the
    lines that could not be translated. Both are empty when the plugin ships no
    CMakeLists.txt. The errors are not raised here: they fail the build of the
    platform's runner, so a plugin that cannot be linked on Windows still
    builds everywhere else.
    """
    path = platform + "/CMakeLists.txt"
    p = pkg.path(path)
    if not p.exists:
        return parse_cmake_link_libraries("", platform, path)
    return parse_cmake_link_libraries(ctx.read(p), platform, path)

def _format_link_attrs(link):
    """The `linkopts` / `link_errors` attributes of a plugin library target."""
    attrs = ""
    if link.linkopts:
        attrs += "    linkopts = %s,\n" % repr(link.linkopts)
    if link.errors:
        attrs += "    link_errors = %s,\n" % repr(link.errors)
    return attrs

def _detect_android_source_dir(pkg):
    """Return the Android source dir if it contains Kotlin/Java files.

    Pub plugins use the standard Android directory layout
    `android/src/main/{kotlin,java}/`.
    """
    if _has_files_under(pkg, "android/src/main", _ANDROID_SRC_EXTENSIONS):
        return "android/src/main"
    return ""

def _detect_android_resources(pkg):
    """True when the plugin ships Android resources at `android/src/main/res/`.

    The standard AGP resource location. Detected resources are compiled
    into the generated `kt_android_library` via `resource_files` so the
    plugin's `R` class resolves and the resources merge into the
    consuming APK — same as any Gradle-built Android library.
    """
    return _has_files_under(pkg, "android/src/main/res")

def parse_gradle_android_namespace(content):
    """Extract `android.namespace` from a Gradle build script.

    Handles the AGP-8 assignment forms
    `namespace = 'com.example'` (Groovy) / `namespace = "com.example"`
    (Kotlin DSL) and the Groovy method-call form `namespace 'com.example'`.

    Args:
        content: The `build.gradle` / `build.gradle.kts` file content.

    Returns:
        The declared namespace, or empty string when the script
        declares none.
    """
    for line in gradle_statements(content):
        if not line.startswith("namespace"):
            continue
        rest = line[len("namespace"):].strip()
        if rest.startswith("="):
            rest = rest[1:].strip()
        for quote in ("'", '"'):
            if rest.startswith(quote):
                end = rest.find(quote, 1)
                if end > 0:
                    return rest[1:end]
    return ""

def parse_android_manifest_package(content):
    """Extract the `package` attribute from an AndroidManifest.xml.

    The pre-AGP-8 way for a library to declare its namespace.

    Args:
        content: The AndroidManifest.xml file content.

    Returns:
        The `package` attribute of the `<manifest>` element, or empty
        string when the manifest carries none.
    """
    start = content.find("<manifest")
    if start < 0:
        return ""
    end = content.find(">", start)
    if end < 0:
        return ""
    tag = content[start:end]
    for quote in ('"', "'"):
        marker = "package=" + quote
        idx = tag.find(marker)
        if idx >= 0:
            close = tag.find(quote, idx + len(marker))
            if close >= 0:
                return tag[idx + len(marker):close]
    return ""

def _java_package_problem(name):
    """Why `name` is not a Java package name, or "".

    The namespace of a plugin is written into its generated `BuildConfig.java`,
    the manifest synthesized for a plugin with resources and the library's
    `custom_package`. It is read
    from the package's Gradle script or manifest, so it has to be a plain
    dotted name of identifiers before it goes anywhere near them.
    """
    for part in name.split("."):
        if not part:
            return "has an empty segment"
        for i, c in enumerate(part.elems()):
            letter = ("a" <= c and c <= "z") or ("A" <= c and c <= "Z") or c == "_"
            digit = "0" <= c and c <= "9"
            if not (letter or (digit and i > 0)):
                return "has the character {} where a Java identifier has none".format(repr(c))
    return ""

def _java_package_message(package, source, name):
    """Why the namespace `name` cannot be the plugin's Android package, naming the package and its source, or ""."""
    problem = _java_package_problem(name) if name else ""
    if not problem:
        return ""
    return "package {}: the Android namespace {} (from {}) is not a Java package name: it {}.".format(
        package,
        repr(name),
        source,
        problem,
    )

def _android_gradle_script(pkg):
    """The plugin's Gradle build script: `android/build.gradle`, else its `.kts`.

    Gradle runs `build.gradle` when a project has both, so every reader of the
    script reads that one.

    Returns:
        The path, or `None` when the plugin has neither.
    """
    for filename in ("android/build.gradle", "android/build.gradle.kts"):
        p = pkg.path(filename)
        if p.exists:
            return p
    return None

def _detect_android_namespace(ctx, pkg):
    """Resolve the plugin's Android namespace the way AGP does.

    AGP determines a library's namespace from `android.namespace` in
    `build.gradle(.kts)`, falling back to the manifest's `package`
    attribute for pre-AGP-8 projects. The namespace is where the
    generated `R` and `BuildConfig` classes live, so resource
    references like `R.drawable.ic_mic` only resolve when we use the
    same one. Returns empty string when the plugin declares neither.
    """
    script = _android_gradle_script(pkg)
    if script:
        namespace = parse_gradle_android_namespace(ctx.read(script))
        if namespace:
            return namespace
    manifest_path = pkg.path("android/src/main/AndroidManifest.xml")
    if manifest_path.exists:
        return parse_android_manifest_package(ctx.read(manifest_path))
    return ""

def _detect_android_manifest(pkg):
    """Return the plugin's `android/src/main/AndroidManifest.xml` path if present.

    AGP's `ManifestMerger2` combines each Android library's manifest into
    the consuming app's final AndroidManifest.xml at build time. Plugins
    routinely declare `<activity>`, `<service>`, `<receiver>`,
    `<provider>`, `<uses-permission>`, and `<queries>` entries this way
    (e.g. url_launcher_android's WebViewActivity, record_android's
    RECORD_AUDIO permission). `rules_android`'s `android_binary` runs
    the equivalent merger over its dep graph; a `kt_android_library`
    (which extends `android_library`) participates if it sets
    `manifest = "..."`. Returns the path relative to the spoke root, or
    empty when the plugin ships no manifest.
    """
    if pkg.path("android/src/main/AndroidManifest.xml").exists:
        return "android/src/main/AndroidManifest.xml"
    return ""

def _podspec(ctx, pkg, directory):
    """The podspec in `directory`: `<package>.podspec`, else the only one there, else None."""
    named = pkg.path("{}/{}.podspec".format(directory, ctx.attr.package_name))
    if named.exists:
        return named
    d = pkg.path(directory)
    if not d.exists:
        return None
    found = [f for f in d.readdir() if f.basename.endswith(".podspec")]
    return found[0] if len(found) == 1 else None

def _platform_native_build(ctx, pkg, platform, info):
    """What builds the plugin's native code for `platform` that rules_flutter does not run, or "".

    Reads the platform's build file (see `unbuilt_native_code.bzl`) and the
    platform's `ffiPlugin` in the pubspec.
    """
    ffi_plugin = info.get("ffiPlugin", False) == True
    if platform == "android":
        script = _android_gradle_script(pkg)
        path = "android/" + script.basename if script else ""
        mechanism = gradle_native_build(ctx.read(script), path) if script else ""
        build = "its Gradle build ({})".format(path) if script else "its Gradle build"
    elif platform in ("ios", "macos"):
        shared_darwin = info.get("sharedDarwinSource", False) == True
        if _apple_manifest_dir(ctx, pkg, platform, shared_darwin):
            # Flutter builds a plugin with a Package.swift with Swift Package
            # Manager, whatever its podspec runs and whether or not it is an
            # FFI plugin, and so does rules_flutter (`apple_plugin_repo.bzl`).
            return ""
        directory = "darwin" if shared_darwin else platform
        podspec = _podspec(ctx, pkg, directory)
        path = "{}/{}".format(directory, podspec.basename) if podspec else ""
        mechanism = podspec_native_build(ctx.read(podspec), path) if podspec else ""
        build = "its podspec ({})".format(path) if podspec else "its podspec"
    else:
        path = platform + "/CMakeLists.txt"
        cmake = pkg.path(path)
        mechanism = cmake_native_build(ctx.read(cmake), path) if cmake.exists else ""
        build = "its CMake build ({})".format(path)
    if not mechanism and ffi_plugin:
        mechanism = ffi_plugin_native_build(build)
    return mechanism

def _podspec_dropped_fields(ctx, pkg, version, platform, info, pub_dependencies):
    """The message for what the platform's podspec adds that rules_flutter drops, or "".

    Only where the plugin is built from its podspec: one with a Package.swift
    is built from that.
    """
    shared_darwin = info.get("sharedDarwinSource", False) == True
    if _apple_manifest_dir(ctx, pkg, platform, shared_darwin):
        return ""
    directory = "darwin" if shared_darwin else platform
    podspec = _podspec(ctx, pkg, directory)
    if not podspec:
        return ""
    fields = podspec_dropped_fields(ctx.read(podspec), platform, pub_dependencies)
    if not fields:
        return ""
    path = "{}/{}".format(directory, podspec.basename)
    return podspec_dropped_fields_message(ctx.attr.package_name, version, platform, path, fields)

def _detect_unbuilt_native_code(ctx, pkg, version, plugin_block, pub_dependencies):
    """The plugin's native code rules_flutter does not build, per platform.

    Returns:
        A dict of platform (`android`, `ios`, `macos`, `linux`, `windows`) to
        the message its build fails with, for each platform the pubspec
        declares whose build makes a library rules_flutter cannot, for each
        iOS or macOS platform whose podspec adds to the build what
        rules_flutter drops (`podspec_dropped_fields`), and for each whose
        Package.swift depends on a directory outside the plugin.
    """
    out = {}
    for platform in ("android", "ios", "macos", "linux", "windows"):
        info = plugin_block.platforms.get(platform)
        if info == None:
            continue
        mechanism = _platform_native_build(ctx, pkg, platform, info)
        apple_library = platform in ("ios", "macos") and _builds_apple_library(ctx, pkg, platform, info)
        dropped = _podspec_dropped_fields(ctx, pkg, version, platform, info, pub_dependencies) if apple_library and not mechanism else ""
        if mechanism:
            out[platform] = unbuilt_native_code_message(
                ctx.attr.package_name,
                version,
                platform,
                mechanism,
            )
        elif dropped:
            out[platform] = dropped
        elif apple_library:
            # The sources are compiled, so the plugin's Package.swift says
            # what else that compile needs: a directory outside the plugin
            # fails the platform's build. (Its settings are the Apple
            # repository's to apply.)
            manifests = _apple_manifests(ctx, pkg, platform, info.get("sharedDarwinSource", False) == True)
            outside = _swiftpm_path_dependencies_message(ctx.attr.package_name, platform, manifests)
            if outside:
                out[platform] = outside
    return out

def library_override_error(package, libraries, overlay, plugin_platforms):
    """Why the root's `<platform>_library` annotations of a package cannot apply, or None.

    Args:
        package: The package's name.
        libraries: Its annotation's `libraries`: platform to the label of the
            library that replaces the generated one there.
        overlay: Whether a plugin overlay builds the package.
        plugin_platforms: The platforms the pubspec's `flutter.plugin.platforms`
            lists, or None when the package is not a Flutter plugin.

    Returns:
        The message for the first platform that cannot be replaced, or None.
    """
    for platform in sorted(libraries.keys()):
        what = "`flutter_pub.annotation(package = \"{pkg}\", {platform}_library = \"{label}\")` replaces {pkg}'s {name} library".format(
            pkg = package,
            platform = platform,
            label = libraries[platform],
            name = PLATFORM_NAMES[platform],
        )
        if overlay:
            return what + (
                ", and the plugin overlay of {pkg} supplies its own targets. Build the library " +
                "in the overlay and remove `{platform}_library`, or drop the overlay."
            ).format(pkg = package, platform = platform)
        if plugin_platforms == None:
            return what + (
                ", and {pkg} is not a Flutter plugin: its pubspec has no `flutter.plugin` block. " +
                "Remove the annotation."
            ).format(pkg = package)
        if platform not in plugin_platforms:
            return what + (
                ", and its pubspec lists no `{platform}` under `flutter.plugin.platforms` ({listed}), " +
                "so the plugin has nothing to register there. Remove `{platform}_library`."
            ).format(
                platform = platform,
                listed = ", ".join(sorted(plugin_platforms)) if plugin_platforms else "it lists none",
            )
    return None

def make_android_library_alias_content(label):
    """An `android/BUILD.bazel` whose `:lib` is the library the root's `android_library` annotation names.

    The member and the package's library name `//android:lib` on Android,
    whatever builds it, so the replacement takes its place there.
    """
    return """
alias(
    name = "lib",
    actual = {label},
    visibility = ["//visibility:public"],
)
""".format(label = repr(label))

def make_android_failing_build_content(message):
    """An `android/BUILD.bazel` whose `:lib` fails at analysis with `message`.

    Written for a plugin whose Android native code rules_flutter does not
    build (see `unbuilt_native_code.bzl`), whose Java level it cannot read
    (`android_plugin_jvm_target.bzl`), or whose namespace cannot be the
    library's, when no overlay builds the package. An Android build that
    links the plugin reaches `:lib` through its member's `exports` and fails;
    other platforms never analyse it, and the package still loads, so that
    `bazel query` over the member's dependencies works.
    """
    return FAILING_TARGETS_LOAD + failing_targets(["lib"], message)

def _parse_consumer_proguard_files(content):
    """Extract `consumerProguardFiles` paths from a Gradle build script.

    AGP plugins declare reflection-keep rules they need consumers to
    apply via:
      consumerProguardFiles 'consumer-rules.pro'         (Groovy)
      consumerProguardFiles "consumer-rules.pro"         (Groovy)
      consumerProguardFiles("consumer-rules.pro")        (Kotlin DSL)
    Multiple files per declaration are comma-separated. Returns a sorted,
    deduplicated list of paths. Permissive matching by design: false
    positives in comments / strings are filtered out by the existence
    check downstream.
    """
    paths = {}
    for raw_line in content.split("\n"):
        line = raw_line.strip()
        if "consumerProguardFiles" not in line:
            continue

        # Snip everything after the keyword and pull paths out of the
        # quoted segments. Supports both Groovy ('...') and Kotlin DSL
        # ("..."), and handles comma-separated multi-arg invocations.
        rest = line.split("consumerProguardFiles", 1)[1]
        for quote in ("'", '"'):
            idx = 0
            for _ in range(rest.count(quote) // 2):
                start = rest.find(quote, idx)
                if start < 0:
                    break
                end = rest.find(quote, start + 1)
                if end < 0:
                    break
                paths[rest[start + 1:end]] = True
                idx = end + 1
    return sorted(paths.keys())

def _detect_consumer_proguard_specs(ctx, pkg, problems):
    """Find the plugin's `consumer-rules.pro` files, declared via Gradle.

    Reads `android/build.gradle` (or `android/build.gradle.kts`),
    parses `consumerProguardFiles` declarations, and returns the labels,
    in the spoke's `android/` sub-package, of the files that exist. Empty when the plugin doesn't ship
    consumer rules. AGP propagates these into the consuming app's R8
    invocation; rules_android does the same when they appear in
    `kt_android_library(proguard_specs = [...])` and the binary has
    R8 enabled.
    """
    paths = []
    script = _android_gradle_script(pkg)
    if script:
        for relpath in _parse_consumer_proguard_files(ctx.read(script)):
            if pkg.path("android/" + relpath).exists:
                paths.append(pkg.android_label("android/" + _checked_file_name(
                    ctx.attr.package_name,
                    "consumerProguardFiles file",
                    relpath,
                    problems,
                )))
    return paths

def _package_relative(path):
    """`path` with its `.` and `..` segments resolved, or None when it leaves the package."""
    out = []
    for segment in path.split("/"):
        if segment in ("", "."):
            continue
        if segment == "..":
            if not out:
                return None
            out.pop()
        else:
            out.append(segment)
    return "/".join(out)

def _read_applied_scripts(ctx, pkg, content):
    """The text of each script the Gradle build `content` applies that the package has, by the path it names."""
    applied = {}
    for path in gradle_applied_scripts(content):
        relative = None if path.startswith("/") else _package_relative("android/" + path)
        if relative == None:
            continue
        applied_path = pkg.path(relative)
        if applied_path.exists and not applied_path.is_dir:
            applied[path] = ctx.read(applied_path)
    return applied

def _read_gradle_properties(ctx, pkg):
    """The properties of the package's `android/gradle.properties`, which Gradle gives the plugin's project."""
    path = pkg.path("android/gradle.properties")
    return parse_gradle_properties(ctx.read(path)) if path.exists and not path.is_dir else {}

def _plugin_project_libraries(ctx, projects, pubspec_dependencies):
    """The Android libraries of the other plugins the plugin's Android library depends on.

    Flutter's Gradle build makes each plugin's project depend on the project
    of every plugin with an Android implementation that its pubspec.yaml
    lists under `dependencies:` (not `dev_dependencies:`), and names each
    plugin's project after its package, so `api project(":firebase_core")`
    in the plugin's own Gradle build is firebase_core's Android library too.
    Each is the library its package's repository generates.

    Args:
        ctx: The repository context.
        projects: `parse_gradle_maven_dependencies`' `projects`.
        pubspec_dependencies: The packages the plugin's pubspec.yaml lists
            under `dependencies:`.

    Returns:
        `struct(labels, error)`: the libraries' labels, or the message the
        plugin's Android build fails with when a project its Gradle build
        names is no plugin of the locks with an Android library.
    """
    index = read_index(ctx, ctx.attr.prefix)

    def library_of(package):
        if package not in index.built and package not in index.other:
            return None
        repo = source_repo(package, owner_prefix(index, package))
        path = ctx.path(source_file(index, package, MEMBER_FILE))

        # Watched before the existence check, so the file appearing or
        # going away refetches this repository.
        ctx.watch(path)
        if path.exists and json.decode(ctx.read(path)).get("android_lib", False):
            return "@{}//android:lib".format(repo)
        return None

    labels = []

    # As Flutter's Gradle build, a dependency that is not a plugin with an
    # Android implementation adds nothing.
    for package in sorted(pubspec_dependencies):
        label = library_of(package)
        if label and label not in labels:
            labels.append(label)
    missing = []
    for p in projects:
        label = library_of(p.package)
        if not label:
            missing.append(p)
        elif label not in labels:
            labels.append(label)
    if missing:
        return struct(labels = [], error = (
            "{package}'s Gradle build depends on the Android projects of " +
            "packages that are not plugins of the locks with an Android library:" +
            "\n\n{lines}\n\nFlutter's Gradle build names each plugin's project " +
            "after its package. Add the package to the app's pubspec.yaml, or, if " +
            "it is there, it has no Android library to depend on."
        ).format(
            package = ctx.attr.package_name,
            lines = "\n".join(["    %s:%d: %s (package:%s)" % (p.script, p.line_number, p.line, p.package) for p in missing]),
        ))
    return struct(labels = labels, error = "")

def _read_plugin_build_config_fields(ctx, pkg, pubspec_version):
    """The fields the plugin's Gradle build adds to its `BuildConfig` (`parse_gradle_build_config_fields`)."""
    script = _android_gradle_script(pkg)
    if not script:
        return struct(fields = [], unread = [], unknown = sorted(ctx.attr.build_config_fields.keys()))
    content = ctx.read(script)
    return parse_gradle_build_config_fields(
        content,
        applied = _read_applied_scripts(ctx, pkg, content),
        properties = _read_gradle_properties(ctx, pkg),
        script = "android/" + script.basename,
        pubspec_version = pubspec_version,
        annotated = ctx.attr.build_config_fields,
    )

def _read_plugin_jvm_level(ctx, pkg):
    """The Java/Kotlin level the plugin's Gradle build compiles its Android sources at.

    Reads `android/build.gradle` (else the `.kts`), the scripts of the
    package it applies and its `gradle.properties` (see
    `parse_gradle_jvm_level`).

    Returns:
        `struct(level, error)`: the Java major version, or the message an
        Android build of the plugin fails with when the level is not known or
        rules_kotlin cannot compile at it.
    """
    script = _android_gradle_script(pkg)
    if not script:
        return struct(level = AGP_DEFAULT_JVM_LEVEL, error = "")
    content = ctx.read(script)
    applied = _read_applied_scripts(ctx, pkg, content)
    script_path = "android/" + script.basename
    parsed = parse_gradle_jvm_level(content, applied, _read_gradle_properties(ctx, pkg), script = script_path)
    if parsed.unread:
        return struct(level = None, error = unread_jvm_level_message(ctx.attr.package_name, parsed.unread))
    if kotlinc_jvm_target(parsed.level) == None:
        return struct(level = None, error = unsupported_jvm_level_message(ctx.attr.package_name, script_path, parsed.level))
    return struct(level = parsed.level, error = "")

def _read_plugin_maven_deps(ctx, pkg):
    """Parse the spoke's `android/build.gradle*` Maven dependencies.

    Reads the package's Gradle build file (`build.gradle`, else the `.kts`),
    the scripts of the package it applies and its `gradle.properties`.
    Returns the parse result of `parse_gradle_maven_dependencies` (the
    plugin's Maven group, the declared dependencies and BoMs and the lines it
    did not check), with `script`, the file's path in the package, and
    `properties`. All empty when the package has no Gradle script.
    """
    script = _android_gradle_script(pkg)
    properties = _read_gradle_properties(ctx, pkg)
    content = ctx.read(script) if script else ""
    script_path = "android/" + script.basename if script else ""
    parsed = parse_gradle_maven_dependencies(
        content,
        applied = _read_applied_scripts(ctx, pkg, content),
        properties = properties,
        script = script_path,
    )
    return struct(
        group = parsed.group,
        deps = parsed.deps,
        boms = parsed.boms,
        projects = parsed.projects,
        unread = parsed.unread,
        script = script_path,
        properties = properties,
    )

def _declaration_dict(d):
    out = {
        "configuration": d.configuration,
        "coordinate": d.group + ":" + d.artifact,
        "version": d.version,
        "line": d.line,
        "checked": d.checked,
    }
    if d.version_parts:
        out["version_parts"] = d.version_parts
    return out

def _maven_dep_dicts(parsed):
    """The parsed dependencies as the dicts `maven_deps.json` records."""
    return [
        dict(_declaration_dict(d), kind = d.kind, exclusions = d.exclusions)
        for d in parsed.deps
    ]

def _bom_dicts(parsed):
    """The parsed BoMs as the dicts `maven_deps.json` records."""
    return [_declaration_dict(d) for d in parsed.boms]

def _unread_dicts(parsed):
    """The lines the parser did not check, as `maven_deps.json` records them."""
    return [
        {"line": u.line, "line_number": u.line_number, "script": u.script, "why": u.why}
        for u in parsed.unread
    ]

def _annotated_dicts(labels):
    """The `flutter_pub.annotation` labels as the dicts `maven_deps.json` records.

    The hub, which knows what `@rules_flutter_maven` resolved, turns each into
    the artifact it stands for.
    """
    return [{"label": label, "name": label.rsplit("//:", 1)[1]} for label in labels]

def _write_maven_deps(ctx, pkg, version, deps, unread, script, annotated = [], boms = []):
    """Record the Maven dependencies the Android check of the hub reads.

    Written for every spoke, so `@flutter_pub_android_maven` can read
    all of them: empty for a package that is not an Android plugin with
    sources. For a plugin whose `android/BUILD.bazel` an overlay supplies,
    the dependencies its Gradle build declares and no unread lines. At the
    root of the spoke, as a package with no Android library has no `android/`
    package. `script` is the Gradle script's path in the package, which the
    warning about `unread` lines names. `annotated` are the labels the root's
    `flutter_pub.annotation` added to the library. `boms` are the BoMs its
    Gradle build declares. The package's `gradle.properties` is recorded too,
    since another plugin's build may read it; `pkg` is the package's files
    (`_package_files`), None for a package with none.
    """
    ctx.file(MAVEN_DEPS_FILE, json.encode({
        "package": ctx.attr.package_name,
        "version": version,
        "script": script,
        "deps": deps,
        "boms": boms,
        "properties": _read_gradle_properties(ctx, pkg) if pkg else {},
        "unread": unread,
        "annotated": _annotated_dicts(annotated),
    }) + "\n")

_DESKTOP_HDR_EXTS = ("h", "hh", "hpp")
_DESKTOP_C_EXTS = ("cc", "cpp", "c")

def _desktop_sources(pkg, platform):
    """The labels of a Linux or Windows plugin's C/C++ sources and headers.

    Every file below `<platform>/` but its `test/` and `example/`: pub
    plugins routinely ship integration tests next to their plugin source,
    which are never linked into the runner.

    Returns:
        `struct(srcs, hdrs)`, for `make_flutter_member_build_content`.
    """
    exclude = [platform + "/test", platform + "/example"]
    return struct(
        srcs = [pkg.label(f) for f in pkg.files_under(platform, _DESKTOP_C_EXTS, exclude)],
        hdrs = [pkg.label(f) for f in pkg.files_under(platform, _DESKTOP_HDR_EXTS, exclude)],
    )

def _files_in(pkg, rel_dir):
    """The files directly in `<package>/<rel_dir>`, as package-relative paths.

    Not the files below it: Flutter does not recurse into a listed
    directory, which is what keeps `assets/` from shipping `assets/dev/`.
    A directory that is not there lists nothing.
    """
    directory = pkg.path(rel_dir)
    if not directory.exists:
        return []
    return sorted([
        "{}/{}".format(rel_dir, child.basename)
        for child in directory.readdir()
        if not child.is_dir
    ])

def _file_name_problem(path):
    """Why `path` cannot be the name of a file in a BUILD file, or "".

    Every file a package lists (assets, fonts, shaders, and the files under a
    listed directory) becomes a label in the spoke's generated BUILD file, so a
    name has to be one a label can carry. A quote or a `$` is fine: the name is
    written as a string literal (`repr`), never spliced into the BUILD file's
    text. A colon, a backslash, a control character and a path that leaves the
    package or is not normalised are not.
    """
    if not path:
        return "is empty"
    for c in path.elems():
        if c == ":":
            return "contains a colon, which a Bazel label cannot"
        if c == "\\":
            return "contains a backslash, which a Bazel label cannot"
        if c < " " or c == "\177":
            return "contains a control character"
    for segment in path.split("/"):
        if segment in ("", ".", ".."):
            return "is not a normalised path inside the package (it has an empty, `.` or `..` segment)"
    return ""

def _checked_file_name(package, what, path, problems):
    """Return `path`, adding to `problems` what names the package and the file it cannot hold."""
    problem = _file_name_problem(path)
    if problem:
        problems.append("package {}: the {} {} {}, so rules_flutter cannot put it in the package's BUILD file.".format(
            package,
            what,
            repr(path),
            problem,
        ))
    return path

def _other_packages(ctx):
    """The files of the other packages of the lock that a package's pubspec names.

    A pubspec may list `packages/<other>/<rest>`, the file `lib/<rest>` of
    another package (see `_packages_entry`), which is named by its label
    where that package's files are (`package_root_file`): never linked in,
    and never under this package's root. The other package's files are
    watched, so that a cached copy of this repository is checked against
    them.

    Returns:
        `struct(get, local)`. `get(what, path, other, problems)` is the
        `_package_files` of the package `other`, or None, adding to
        `problems` what names the entry (`what`, `path`), for a package the
        lock does not build. `local()` is whether one of them is a local
        package, whose files are the user's.
    """
    found = {}
    local_packages = []

    def get(what, path, other, problems):
        if other in found:
            return found[other]
        index = read_index(ctx, ctx.attr.prefix)
        if other not in index.built:
            problems.append("package {}: the {} {} names the package {}, which the lock does not build.".format(ctx.attr.package_name, what, repr(path), other))
            return None
        marker = package_root_file(index, other)
        root = ctx.path(marker).dirname
        is_local = marker == source_file(index, other, marker.name)
        if is_local:
            local_packages.append(other)
        else:
            ctx.watch_tree(root)
        prefix = str(marker.same_package_label(marker.name)).removesuffix(marker.name)
        found[other] = _package_files(other, root, prefix, None, is_local)
        return found[other]

    def local():
        return bool(local_packages)

    return struct(get = get, local = local)

def _font_source(ctx, pkg, others, path, problems):
    """The file of the font a package lists at `path`, and its `asset` if it is another package's.

    As in flutter_tools, `packages/<other>/<rest>` that is no file of this
    package is the file `<rest>` of the `lib/` of the package `<other>`, this
    one or another, which need not list it (see `_packages_entry`). A file of
    another package is named where it is (see `_other_packages`). Its
    `flutter_font` keeps `path` as its `asset`.

    Returns:
        `struct(src, asset)`: the label of the file, and `path` or None.
    """
    named = _packages_entry(pkg, path)
    if named == None:
        return struct(src = pkg.label(path), asset = None)
    package = ctx.attr.package_name
    if named.package == package:
        source = pkg.path("lib/" + named.rest)
        if not source.exists or source.is_dir:
            problems.append("package {}: it lists the font file {}, but neither that file nor lib/{} exists.".format(package, repr(path), named.rest))
        return struct(src = pkg.label("lib/" + named.rest), asset = path)
    other = others.get("font file", path, named.package, problems)
    if other == None:
        return struct(src = None, asset = path)
    source = other.path("lib/" + named.rest)
    if not source.exists or source.is_dir:
        problems.append("package {}: the font file {} names lib/{} of the package {}, which has no such file.".format(package, repr(path), named.rest, named.package))
    return struct(src = other.label("lib/" + named.rest), asset = path)

def _font_families(ctx, pkg, others, parsed_fonts, problems):
    """The font families a package declares, for `make_flutter_member_build_content`.

    Args:
        ctx: The repository context.
        pkg: The package's files (`_package_files`).
        others: The files of the other packages it names (`_other_packages`).
        parsed_fonts: `flutter_assets_block().fonts`.
        problems: What keeps the package from being built, added to.

    Returns:
        A list of `struct(family, fonts)`, each font a `struct(src, asset,
        weight, style)`: the label of its file, the `asset` of a font of
        another package or None, and its weight and style or None.
    """
    families = []
    for entry in parsed_fonts:
        fonts = []
        for font in entry.fonts:
            source = _font_source(ctx, pkg, others, _checked_file_name(ctx.attr.package_name, "font file", font.asset, problems), problems)
            fonts.append(struct(src = source.src, asset = source.asset, weight = font.weight, style = font.style))
        families.append(struct(family = entry.family, fonts = fonts))
    return families

def _format_font_targets(families):
    """The `flutter_font_family` targets of `families`, and the `flutter_font`s of their fonts with a weight, style or `asset`.

    Returns:
        `struct(targets, labels)`: the BUILD source of the targets, and the
        labels of the families, for the member's `fonts`.
    """
    targets = []
    labels = []
    for i, family in enumerate(families):
        name = "font_family_{}".format(i)
        fonts = []
        for j, font in enumerate(family.fonts):
            if font.weight == None and font.style == None and font.asset == None:
                fonts.append(font.src)
                continue
            font_name = "{}_{}".format(name, j)
            attrs = ["    name = {},".format(repr(font_name))]
            if font.asset != None:
                attrs.append("    asset = {},".format(repr(font.asset)))
            attrs.append("    src = {},".format(repr(font.src)))
            if font.style != None:
                attrs.append("    style = {},".format(repr(font.style)))
            if font.weight != None:
                attrs.append("    weight = {},".format(font.weight))
            targets.append("\nflutter_font(\n{}\n)".format("\n".join(attrs)))
            fonts.append(":" + font_name)
        targets.append("""
flutter_font_family(
    name = {name},
    family = {family},
    fonts = {fonts},
)""".format(name = repr(name), family = repr(family.family), fonts = _format_label_list_literal(fonts)))
        labels.append(":" + name)
    return struct(targets = targets, labels = labels)

def _with_variants(pkg, package, path, problems, listed = None):
    """`path` if it is a file, and the files of that name in its `<number>x/` siblings.

    The resolution variants of an image are found beside it, in the
    directories next to it named for a scale (see `variant_scale`), as
    flutter_tools finds them. The listed file itself need not exist when a
    variant does; when neither does, the package lists something it does not
    ship, which `flutter build` fails on and so does this: that is added to
    `problems`, and there are no files. `listed` is the entry as the pubspec
    writes it, when that is not `path`.
    """
    slash = path.rfind("/")
    prefix = path[:slash + 1]
    name = path[slash + 1:]
    found = []
    if pkg.path(path).exists:
        found.append(path)
    beside = pkg.path(prefix.rstrip("/") or ".")
    if beside.exists:
        for sibling in beside.readdir():
            if sibling.is_dir and variant_scale(sibling.basename) != None:
                variant = sibling.get_child(name)
                if variant.exists and not variant.is_dir:
                    found.append("{}{}/{}".format(prefix, sibling.basename, name))
    if not found:
        if listed:
            problems.append("package {}: it lists the asset {}, but neither that file nor {} nor a resolution variant of it exists.".format(package, repr(listed), path))
        else:
            problems.append("package {}: it lists the asset {}, but neither that file nor a resolution variant of it exists.".format(package, repr(path)))
    return sorted(found)

def _build_assets(pkg, others, package, parsed_assets, flavors, bundle_paths, problems):
    """Expand the package's `flutter: assets:` entries into files.

    Bazel needs an explicit label per file, so each entry is expanded at
    repo-rule time as flutter_tools expands it. A file entry is the file and
    its resolution variants. A directory entry (a trailing slash) is the files
    directly in it, each with its variants, and nothing from the directories
    below it, which need an entry of their own.

    An entry with `flavors:` ships in builds of one of those flavors (the
    `flavor` of the application), and in no build without a flavor. An entry
    with `platforms:` ships in builds for those platforms only; a file that
    several entries list ships wherever any of them does.

    A file entry `packages/<package>/<path>` may be the file `<path>` of the
    `lib/` of this package or another (see `_packages_entry`), bundled as
    `packages/<package>/<path>`; its variants are the ones beside that file,
    bundled beside it. A file of another package is named where it is (see
    `_other_packages`). A directory entry is never read that way, as
    flutter_tools reads it.

    Args:
        pkg: The package's files (`_package_files`).
        others: The files of the other packages it names (`_other_packages`).
        package: The package name.
        parsed_assets: The package's parsed `flutter: assets:` entries.
        flavors: The package's `flavor_restrictions`, shared with its shaders.
        bundle_paths: The package's `_bundle_paths`, shared with its shaders.
        problems: What keeps the package from being built, added to.

    Returns:
        struct(labels, platforms, keys, borrowed): `labels` is the `assets`
        of the package's target, sorted; `platforms` maps the key of each file
        that ships on some platforms only to those platforms; `keys` holds the
        key of every file: its path in the package, or for a file of another
        package the `packages/<other>/<path>` it is listed by; `borrowed` maps
        the label of each file of another package to that key.
    """
    files = {}
    keys = {}
    borrowed_files = {}
    restrictions = _platform_restrictions()
    for entry in parsed_assets:
        path = entry.path
        if path.endswith("/"):
            mains = [(pkg, _checked_file_name(package, "asset file", f, problems), None, "", "", False) for f in _files_in(pkg, path.rstrip("/"))]
        else:
            listed = _checked_file_name(package, "asset file", path, problems)
            named = _packages_entry(pkg, listed)
            if named == None:
                mains = [(pkg, listed, None, "", "", False)]
            elif named.package == package:
                mains = [(pkg, "lib/" + named.rest, listed, "lib/", "", False)]
            else:
                other = others.get("asset", listed, named.package, problems)
                mains = [(other, "lib/" + named.rest, listed, "lib/", "packages/{}/".format(named.package), True)] if other else []
        for owner, main, remapped_from, strip, add, borrowed in mains:
            for variant in _with_variants(owner, package, main, problems, listed = remapped_from):
                label = owner.label(variant)
                if borrowed:
                    # Keyed by the path it is listed by, as it is bundled.
                    key = add + variant.removeprefix(strip)
                    borrowed_files[label] = key
                else:
                    key = variant
                    bundle_paths.add(variant, add + variant.removeprefix(strip))
                files[label] = True
                keys[key] = True
                restrictions.add(key, entry.platforms)
                conflict = flavors.add(key, path, entry.flavors, main = variant == main)
                if conflict:
                    problems.append(conflict)
    return struct(labels = sorted(files.keys()), platforms = restrictions.platforms(), keys = keys, borrowed = borrowed_files)

def _build_additional_licenses(pkg, package, paths, problems):
    """The labels of the files a package lists under `flutter: licenses:`.

    flutter_tools fails the build when one is missing; here so does the
    package's target, added to `problems` naming the package and the file,
    since a label for it cannot be written.

    Returns:
        The package-relative paths, in the order listed, as labels of the
        package's own files.
    """
    labels = []
    for path in paths:
        _checked_file_name(package, "licence file", path, problems)
        file = pkg.path(path)
        if not file.exists or file.is_dir:
            problems.append("package {}: its `flutter: licenses:` lists {}, which is not a file of the package.".format(package, repr(path)))
        labels.append(pkg.label(path))
    return labels

def _packages_entry(pkg, path):
    """`struct(package, rest)` when a file entry `path` is `packages/<package>/<rest>`, else None.

    As flutter_tools reads an asset or shader entry, `packages/<package>/<rest>`
    that is no file at that path is the file `<rest>` of the `lib/` of the
    package `<package>`, keyed `packages/<package>/<rest>` as listed
    (`material_ui` lists `packages/material_ui/shaders/ink_sparkle.frag`, the
    file `lib/shaders/ink_sparkle.frag`). A file at the path as listed wins.

    For the package itself the file stays where it is, so a shader finds what
    it `#include`s beside it, and the repository writes nothing for it:
    `<rest>` may be below a directory linked from the package's files, which a
    write would land in. It is bundled by `<rest>` (`bundle_paths`), which a
    program keys `packages/<package>/<rest>`. A file of another package is
    named where it is (see `_other_packages`).
    """
    parts = path.split("/", 2)
    if parts[0] != "packages" or len(parts) < 3:
        return None
    as_listed = pkg.path(path)
    if as_listed.exists and not as_listed.is_dir:
        return None
    return struct(package = parts[1], rest = parts[2])

def _bundle_paths():
    """The paths each file of a package is bundled by, from the entries that list it.

    A file is bundled by its own path, and by `<rest>` for an entry
    `packages/<package>/<rest>` that names it as `lib/<rest>`; listed both
    ways, it is bundled by both, as flutter_tools bundles it. `paths()` holds
    the files bundled by any path but their own alone. A file of another
    package is not among them: it is keyed as listed (`other_package_files`).
    """
    keys = {}

    def add(path, bundled_as):
        listed = keys.setdefault(path, [])
        if bundled_as not in listed:
            listed.append(bundled_as)

    def paths():
        return {path: sorted(listed) for path, listed in keys.items() if listed != [path]}

    return struct(add = add, paths = paths)

def _build_shaders(pkg, others, package, parsed_shaders, flavors, bundle_paths, problems):
    """Expand the package's `flutter: shaders:` entries into files.

    The same rules as for assets (see `_build_assets`): an entry with
    `flavors:` ships in builds of those flavors, one with `platforms:` only in
    builds for those platforms. There are no directories and no resolution
    variants. A shader listed as `packages/<package>/<path>` may be a file of
    the package's `lib/` or another package's (see `_packages_entry`), named
    where it is (see `_other_packages`). flutter_tools compiles a shader from
    its own folder, where it finds what it `#include`s, so the GLSL beside a
    shader of another package is among `includes`.

    Args:
        pkg: The package's files (`_package_files`).
        others: The files of the other packages it names (`_other_packages`).
        package: The package name.
        parsed_shaders: The package's parsed `flutter: shaders:` entries.
        flavors: The package's `flavor_restrictions`, shared with its assets.
        bundle_paths: The package's `_bundle_paths`, shared with its assets.
        problems: What keeps the package from being built, added to.

    Returns:
        struct(labels, platforms, keys, borrowed, includes): as
        `_build_assets` returns them, for the `shaders` of the package's
        target, and the labels of the GLSL beside the shaders of other
        packages.
    """
    files = {}
    keys = {}
    borrowed_files = {}
    includes = {}
    restrictions = _platform_restrictions()
    for entry in parsed_shaders:
        listed = _checked_file_name(package, "shader file", entry.path, problems)
        named = _packages_entry(pkg, listed)
        path = listed
        bundled_as = listed
        label = pkg.label(path)
        if named != None and named.package == package:
            path = "lib/" + named.rest
            bundled_as = named.rest
            label = pkg.label(path)
            source = pkg.path(path)
            if not source.exists or source.is_dir:
                problems.append("package {}: it lists the shader {}, but neither that file nor {} exists.".format(package, repr(listed), path))
        elif named != None:
            other = others.get("shader", listed, named.package, problems)
            if other == None:
                continue
            path = "lib/" + named.rest
            source = other.path(path)
            if not source.exists or source.is_dir:
                problems.append("package {}: it lists the shader {}, but the package {} has no file {}.".format(package, repr(listed), named.package, path))
            label = other.label(path)
            folder = path[:path.rfind("/")]
            for sibling in other.path(folder).readdir() if other.path(folder).is_dir else []:
                if not sibling.is_dir and sibling.basename.endswith(_SHADER_SOURCE_EXTENSIONS):
                    includes[other.label(folder + "/" + sibling.basename)] = True
        if named != None and named.package != package:
            # Keyed by the path it is listed by, as it is bundled.
            key = listed
            borrowed_files[label] = key
        else:
            key = path
            bundle_paths.add(path, bundled_as)
        files[label] = True
        keys[key] = True
        restrictions.add(key, entry.platforms)
        conflict = flavors.add(key, entry.path, entry.flavors)
        if conflict:
            problems.append(conflict)
    return struct(labels = sorted(files.keys()), platforms = restrictions.platforms(), keys = keys, borrowed = borrowed_files, includes = sorted(includes.keys()))

def _platform_restrictions():
    """The platforms each file of a package ships on, from the entries that list it.

    A file that several entries list ships wherever any of them does, so one
    entry without `platforms:` makes it unrestricted.
    """
    listed = {}
    unrestricted = {}

    def add(path, platforms):
        if platforms:
            listed[path] = listed.get(path, []) + platforms
        else:
            unrestricted[path] = True

    def restricted():
        return {
            path: sorted({p: True for p in names}.keys())
            for path, names in listed.items()
            if path not in unrestricted
        }

    return struct(add = add, platforms = restricted)

def flavor_restrictions(package):
    """The flavors each file of a package ships in, from the entries that list it.

    Assets and shaders share one tracker per package, as flutter_tools keeps
    one map per package: a file that two entries reach with different flavor
    sets is a conflict, whatever flavor is being built, and fails the
    package as it fails `flutter build`.

    Args:
        package: The package name, for the conflict message.

    Returns:
        struct(add, flavors). `add(path, origin, flavors, main = True)` records
        that the entry written `origin` (a directory ends in `/`) lists the
        file `path` for `flavors`. It returns None, or for a main file whose
        flavors differ from an earlier entry's, flutter_tools' conflict
        message. A resolution variant (`main = False`) is recorded without the
        check, as flutter_tools checks the main file only. `flavors()` is the
        flavors of each file that ships in some flavors only.
    """
    seen = {}

    def describe(origin, flavors):
        if not flavors:
            return 'An entry with the path "{}" does not specify any flavors.'.format(origin)
        return 'An entry with the path "{}" specifies the flavor(s): {}.'.format(
            origin,
            ", ".join(['"{}"'.format(f) for f in flavors]),
        )

    def add(path, origin, flavors, main = True):
        flavors = sorted({f: True for f in flavors}.keys())
        if path not in seen:
            seen[path] = (origin, flavors)
            return None
        earlier_origin, earlier_flavors = seen[path]
        if not main or earlier_flavors == flavors:
            return None
        message = 'package {}: Multiple assets entries include the file "{}", but they specify different lists of flavors.\n{}\n{}'.format(
            package,
            path,
            describe(earlier_origin, earlier_flavors),
            describe(origin, flavors),
        )
        if origin.endswith("/") or earlier_origin.endswith("/"):
            message += "\n\nConsider organizing assets with different flavors into different directories."
        return message

    def restricted():
        return {path: flavors for path, (_, flavors) in seen.items() if flavors}

    return struct(add = add, flavors = restricted)

def _format_label_list_literal(labels, indent = "        "):
    """Render `[":foo", ":bar"]` as a multi-line BUILD source list."""
    if not labels:
        return "[]"
    lines = ["{indent}{label},".format(indent = indent, label = repr(label)) for label in labels]
    return "[\n" + "\n".join(lines) + "\n" + indent[:-4] + "]"

def _format_list_dict_literal(d, indent = "        "):
    """Render `{"foo": ["a", "b"]}` as a multi-line BUILD source dict."""
    lines = ["{indent}{k}: {v},".format(indent = indent, k = repr(k), v = repr(d[k])) for k in sorted(d.keys())]
    return "{\n" + "\n".join(lines) + "\n" + indent[:-4] + "}"

def _format_pub_asset_attrs(font_families, assets, shaders, asset_platforms = {}, shader_platforms = {}, asset_flavors = {}, shader_flavors = {}, additional_licenses = [], bundle_paths = {}, other_package_files = {}, shader_includes = []):
    """Render the pub-asset attrs as BUILD source, omitting empty ones."""
    parts = []
    if font_families:
        parts.append("    fonts = {},".format(_format_label_list_literal(font_families)))
    if assets:
        parts.append("    assets = {},".format(_format_label_list_literal(assets)))
    if asset_platforms:
        parts.append("    asset_platforms = {},".format(_format_list_dict_literal(asset_platforms)))
    if asset_flavors:
        parts.append("    asset_flavors = {},".format(_format_list_dict_literal(asset_flavors)))
    if shaders:
        parts.append("    shaders = {},".format(_format_label_list_literal(shaders)))
    if additional_licenses:
        parts.append("    additional_licenses = {},".format(repr(additional_licenses)))
    if shader_platforms:
        parts.append("    shader_platforms = {},".format(_format_list_dict_literal(shader_platforms)))
    if shader_flavors:
        parts.append("    shader_flavors = {},".format(_format_list_dict_literal(shader_flavors)))
    if bundle_paths:
        parts.append("    bundle_paths = {},".format(_format_list_dict_literal(bundle_paths)))
    if other_package_files:
        parts.append("    other_package_files = {},".format(_format_list_dict_literal(other_package_files)))
    if shaders and shader_includes:
        # What the shaders may `#include`: a package's GLSL anywhere in it,
        # since an include can reach `../`.
        parts.append("    shader_includes = {},".format(_format_label_list_literal(shader_includes)))
    return ("\n".join(parts) + "\n") if parts else ""

# The keys of a `flutter.plugin.platforms` entry, and the attribute of
# `flutter_plugin_platform` each is. `sharedDarwinSource` is none: it says
# where the sources are, and the libraries built from them say that.
_PLUGIN_PLATFORM_KEYS = (
    ("pluginClass", "plugin_class"),
    ("dartPluginClass", "dart_plugin_class"),
    ("dartFileName", "dart_file_name"),
    ("fileName", "file_name"),
    ("ffiPlugin", "ffi_plugin"),
    ("default_package", "default_package"),
    ("package", "package"),
)

# Where flutter_tools reads each key: the rest are of every platform.
_PLUGIN_PLATFORM_KEY_PLATFORMS = {
    "dartFileName": ("android", "ios", "linux", "macos", "windows"),
    "ffiPlugin": ("android", "ios", "linux", "macos", "windows"),
    "fileName": ("web",),
    "package": ("android",),
}

def _format_plugin_platform(platform, info, lib, group = "", annotated_package = ""):
    """The `flutter_plugin_platform` of one `flutter.plugin.platforms` entry, as BUILD source.

    Args:
        platform: The entry's platform.
        info: Its keys and values, as `flutter_plugin_block` projects them.
        lib: The label of the platform's native library, or None.
        group: The Maven group the plugin's Gradle build sets (Android), or "".
        annotated_package: The package, when `lib` is the one the root's
            `flutter_pub.annotation(<platform>_library = ...)` names: the
            target is then a `flutter_annotated_plugin_platform`, which checks
            it saying so.

    Returns:
        The target's BUILD source.
    """
    attrs = {"platform": repr(platform)}
    if annotated_package:
        attrs["annotated_package"] = repr(annotated_package)
    if group and platform == "android":
        attrs["group"] = repr(group)
    if lib:
        attrs["lib"] = repr(lib)
    for key, attr in _PLUGIN_PLATFORM_KEYS:
        value = info.get(key)
        if value in (None, "", False) or platform not in _PLUGIN_PLATFORM_KEY_PLATFORMS.get(key, (platform,)):
            continue
        if key == "ffiPlugin":
            if value == True:
                attrs[attr] = "True"
            continue
        attrs[attr] = repr(str(value))
    attrs = ["    name = {},".format(repr("plugin_" + platform))] + [
        "    {} = {},".format(attr, attrs[attr])
        for attr in sorted(attrs)
    ]
    rule = "flutter_annotated_plugin_platform" if annotated_package else "flutter_plugin_platform"
    return "\n{}(\n{}\n)".format(rule, "\n".join(attrs))

def make_flutter_member_build_content(
        name,
        language_version,
        code_assets,
        unreplaced_hook,
        plugin_platforms = None,
        apple_libs = {},
        apple_macos_privacy_manifests = [],
        apple_ios_privacy_manifests = [],
        linux_sources = None,
        windows_sources = None,
        fonts = [],
        assets = [],
        shaders = [],
        shader_includes = [],
        version = "",
        linux_link = None,
        windows_link = None,
        asset_platforms = {},
        shader_platforms = {},
        additional_licenses = [],
        asset_flavors = {},
        shader_flavors = {},
        bundle_paths = {},
        other_package_files = {},
        has_android_lib = False,
        unbuilt_native_code = {},
        android_group = "",
        libraries = {},
        license_file = "",
        link_hook = "",
        source = None,
        implements = "",
        files = "",
        dependency_constraints = None):
    """Generate BUILD content for the source repository of a Flutter pub package.

    Emits the package's `flutter_pub_member`, a plugin when
    `plugin_platforms` is given and otherwise a package that only
    bundles fonts, assets and shaders (`cupertino_icons`), with a
    `flutter_plugin_platform` for each platform it registers on, its
    `flutter_font_family` targets, and optional per-platform
    `flutter_linux_plugin_library` / `flutter_windows_plugin_library`
    sub-targets. Its Apple libraries are
    in the plugin's Apple repository (`apple_plugin_repo.bzl`), which only
    an iOS or macOS build fetches.

    Android Kotlin/Java sources are exposed via a sibling `android/`
    sub-package (see `make_android_subpackage_build_content`), which the
    member lists under its `exports`, in a `select()` on
    `@platforms//os:android`. Only an Android build analyses that label, so
    only an Android build loads the sub-package: a macOS, web or desktop
    workspace never pays the `@rules_android` / `@rules_kotlin` cost, and an
    Android app links the libraries of the plugins it depends on, no others.

    The member has no dependencies: those belong to the library of the
    package's dependency cycle (`flutter_pub_library`), which the package's
    library repository writes once it knows the cycle.

    Args:
        name: Target name (also the package's name, which its
            `dart_package_metadata` states with its other facts).
        license_file: The package's `NOTICES` or `LICENSE` (`find_pub_license_file`), or "".
        link_hook: Its `hook/link.dart`, or "".
        source: Where it came from (`package_fetched`), as rules_dart's
            `make_pub_member_build_content` takes it, or None.
        files: The label prefix of the files root holding the package's
            files (`<repo>//<dir>:`), as rules_dart's
            `make_pub_member_build_content` takes it, or "" for files of this
            repository.
        dependency_constraints: Its pubspec's version constraint on each
            hosted dependency, by name (`read_pubspec`'s `constraints`), or None when
            they were not read.
        has_android_lib: Whether the package has an `android/` sub-package
            that defines `:lib`, which the member lists under `exports`,
            selected on Android.
        language_version: Dart language version string (e.g. `"3.4"`).
        code_assets: `dart_code_asset` label strings replacing this
            package's build hook output.
        unreplaced_hook: Path of a build hook nothing replaces, or "".
        plugin_platforms: The `flutter.plugin.platforms` dict, of platform
            to its entry's keys and values; None for a package that is not a
            plugin.
        implements: The plugin's `flutter.plugin.implements`, or "".
        apple_libs: Dict of `ios` and `macos` to the label of the plugin's
            library for that platform, in its Apple repository.
        apple_macos_privacy_manifests: Labels of the `PrivacyInfo.xcprivacy` files (macOS).
        apple_ios_privacy_manifests: Labels of the `PrivacyInfo.xcprivacy` files (iOS).
        linux_sources: `struct(srcs, hdrs)`, the labels of the plugin's Linux
            C/C++ sources and headers, or None for no Linux library.
        windows_sources: The same for Windows.
        fonts: The package's font families (`_font_families`).
        assets: Labels of the package's asset files.
        asset_platforms: Dict of package-relative asset path -> the platforms
            it ships on, for the assets a `platforms:` entry restricts.
        asset_flavors: Dict of package-relative asset path -> the flavors
            it ships in, for the assets a `flavors:` entry restricts.
        shaders: Labels of the package's shader files.
        shader_includes: Labels of the GLSL files the shaders may `#include`.
        shader_platforms: Dict of package-relative shader path -> the
            platforms it ships on, for the shaders a `platforms:` entry restricts.
        shader_flavors: Dict of package-relative shader path -> the flavors
            it ships in, for the shaders a `flavors:` entry restricts.
        bundle_paths: Dict of package-relative path -> every path it is
            bundled by, for the files of `lib/` listed as
            `packages/<name>/<path>`.
        other_package_files: Dict of the label of each file of `assets` and
            `shaders` that is another package's to the
            `packages/<other>/<path>` it is listed by, its key.
        version: The resolved package version this spoke was fetched at, or
            empty. Stated only when known, as rules_dart's pub spokes state
            it: its sole use is agreement
            checking when one package name arrives from two hubs, and an
            unstated version never conflicts with a stated one.
        linux_link: The result of `parse_cmake_link_libraries` for the plugin's
            `linux/CMakeLists.txt`, or None.
        windows_link: Same, for `windows/CMakeLists.txt`.
        additional_licenses: Labels of the files `flutter: licenses:` lists.
        unbuilt_native_code: Dict of `ios`, `macos`, `linux` or `windows` to
            the message the build of that platform fails with: the plugin's
            native code there is made by a build rules_flutter does not run
            (`unbuilt_native_code.bzl`). That platform's library is a
            `flutter_unbuilt_plugin_library` instead of compiled sources.
        android_group: The Maven group the plugin's Gradle build sets, which its
            Android `flutter_plugin_platform` states as `group`, or "".
        libraries: Dict of platform to the label of the library the root's
            `flutter_pub.annotation(<platform>_library = ...)` replaces the
            generated one with. An iOS, macOS, Linux or Windows one is that
            platform's `lib`; an Android one is the `android/` package's `:lib`
            (`make_android_library_alias_content`). Each platform is a
            `flutter_annotated_plugin_platform`, which checks the library.

    Returns:
        BUILD.bazel content as a string.
    """
    extra_loads = []
    extra_targets = []

    if unbuilt_native_code:
        extra_loads.append('load("@rules_flutter//flutter/private:generated_repos.bzl", "flutter_unbuilt_plugin_library")')
    if linux_sources:
        extra_loads.append('load("@rules_flutter//flutter:linux.bzl", "flutter_linux_plugin_library")')
    if windows_sources:
        extra_loads.append('load("@rules_flutter//flutter:windows.bzl", "flutter_windows_plugin_library")')

    # NOTE: Android Kotlin/Java sources are NOT compiled in the top-level
    # spoke BUILD. Instead, they're exposed via a sibling `android/`
    # sub-package (see make_android_subpackage_build_content) which loads
    # @rules_android + @rules_kotlin lazily. The member names that package's
    # `:lib` under its `exports`, selected on Android only, so a mac-only /
    # web-only workspace never triggers the parse and doesn't pay the
    # @rules_android / @rules_kotlin cost, and an Android app links the
    # libraries of the plugins it depends on.

    if linux_sources:
        extra_targets.append("""
flutter_linux_plugin_library(
    name = "{name}_linux",
    srcs = {srcs},
    hdrs = {hdrs},
    includes = ["linux/include"],
{link_attrs}    visibility = ["//visibility:public"],
)""".format(
            name = name,
            srcs = _format_label_list_literal(linux_sources.srcs),
            hdrs = _format_label_list_literal(linux_sources.hdrs),
            link_attrs = _format_link_attrs(linux_link) if linux_link else "",
        ))

    if windows_sources:
        extra_targets.append("""
flutter_windows_plugin_library(
    name = "{name}_windows",
    srcs = {srcs},
    hdrs = {hdrs},
    includes = ["windows/include"],
{link_attrs}    visibility = ["//visibility:public"],
)""".format(
            name = name,
            srcs = _format_label_list_literal(windows_sources.srcs),
            hdrs = _format_label_list_literal(windows_sources.hdrs),
            link_attrs = _format_link_attrs(windows_link) if windows_link else "",
        ))

    # The library each platform with unbuilt native code has in its place.
    unbuilt_names = {
        "ios": name + "_apple_ios",
        "linux": name + "_linux",
        "macos": name + "_apple_macos",
        "windows": name + "_windows",
    }
    for platform in sorted(unbuilt_native_code.keys()):
        extra_targets.append("""
flutter_unbuilt_plugin_library(
    name = "{name}",
    message = {message},
    visibility = ["//visibility:public"],
)""".format(name = unbuilt_names[platform], message = repr(unbuilt_native_code[platform])))

    # Each platform's native library, which its `flutter_plugin_platform`
    # gives only to a build for that platform: the Apple ones are in the
    # plugin's Apple repository, which no other build fetches.
    libs = dict(apple_libs)
    for platform in ("ios", "macos"):
        if platform in unbuilt_native_code:
            libs[platform] = ":" + unbuilt_names[platform]
    if linux_sources or "linux" in unbuilt_native_code:
        libs["linux"] = ":{}_linux".format(name)
    if windows_sources or "windows" in unbuilt_native_code:
        libs["windows"] = ":{}_windows".format(name)

    # An annotated Android library is the `android/` package's `:lib`,
    # which the member's `exports` lists; its platform checks it.
    annotated = sorted(libraries.keys())
    for platform in annotated:
        libs[platform] = "//android:lib" if platform == "android" else libraries[platform]

    platform_labels = []
    if plugin_platforms != None:
        for platform in PLUGIN_PLATFORMS:
            if platform not in plugin_platforms:
                continue
            platform_labels.append(":plugin_" + platform)
            extra_targets.append(_format_plugin_platform(
                platform,
                plugin_platforms[platform],
                libs.get(platform),
                android_group,
                annotated_package = name if platform in annotated else "",
            ))
        if len(annotated) < len(platform_labels):
            extra_loads.append('load("@rules_flutter//flutter/private:generated_repos.bzl", "flutter_plugin_platform")')
        if annotated:
            extra_loads.append('load("@rules_flutter//flutter/private:generated_repos.bzl", "flutter_annotated_plugin_platform")')
    platforms_arg = "    platforms = {},\n".format(_format_label_list_literal(platform_labels)) if platform_labels else ""
    if implements and plugin_platforms != None:
        platforms_arg = "    implements = {},\n".format(repr(implements)) + platforms_arg

    font_targets = _format_font_targets(fonts)
    if fonts:
        extra_loads.append('load("@rules_flutter//flutter/private:generated_repos.bzl", "flutter_font", "flutter_font_family")')
        extra_targets.extend(font_targets.targets)

    # Android sources travel through a sibling `android/` sub-package, whose
    # `:lib` the member lists under its `exports` on Android only.
    android_lib_arg = ""
    if has_android_lib:
        android_lib_arg = """    exports = select({
        "@platforms//os:android": ["//android:lib"],
        "//conditions:default": [],
    }),
"""

    # Apple PrivacyInfo.xcprivacy files: thread through `apple_privacy_files`
    # on the flutter_plugin so they propagate via FlutterInfo to the platform
    # application rule, which bundles them via Resources/. Split per-platform
    # via select() so the macOS bundle never picks up iOS-only manifests
    # (and vice versa) — different platforms can declare different privacy
    # uses, and Apple's submission validator aggregates whatever it finds in
    # the per-platform bundle.
    apple_privacy_files_arg = ""
    if apple_macos_privacy_manifests or apple_ios_privacy_manifests:
        macos_lines = "\n".join(["            {},".format(repr(p)) for p in apple_macos_privacy_manifests])
        ios_lines = "\n".join(["            {},".format(repr(p)) for p in apple_ios_privacy_manifests])
        apple_privacy_files_arg = """    apple_privacy_files = select({{
        "@platforms//os:macos": [
{macos_lines}
        ],
        "@platforms//os:ios": [
{ios_lines}
        ],
        "//conditions:default": [],
    }}),
""".format(
            macos_lines = macos_lines,
            ios_lines = ios_lines,
        )

    pub_attrs = _format_pub_asset_attrs(font_targets.labels, assets, shaders, asset_platforms, shader_platforms, additional_licenses = additional_licenses, asset_flavors = asset_flavors, shader_flavors = shader_flavors, bundle_paths = bundle_paths, other_package_files = other_package_files, shader_includes = shader_includes)

    # The member is rules_dart's, with Flutter's rule: its files, language
    # version, hooks, license and source are stated as rules_dart's `pub`
    # states them.
    return make_pub_member_build_content(
        name = name,
        language_version = language_version,
        version = version,
        code_assets = code_assets,
        unreplaced_hook = unreplaced_hook,
        link_hook = link_hook,
        license_file = license_file,
        source = source,
        rule = ("@rules_flutter//flutter/private:generated_repos.bzl", "flutter_pub_member"),
        attrs = platforms_arg + android_lib_arg + apple_privacy_files_arg + pub_attrs,
        loads = "".join([line + "\n" for line in extra_loads]),
        targets = "".join([target + "\n" for target in extra_targets]),
        files = files,
        dependency_constraints = dependency_constraints,
    )

NO_NAMESPACE_MESSAGE = (
    "Plugin ships Android resources (android/src/main/res/) but " +
    "declares no namespace — checked android.namespace in " +
    "build.gradle(.kts), the AndroidManifest.xml package " +
    "attribute, and flutter.plugin.platforms.android.package in " +
    "pubspec.yaml. Without a namespace the R class cannot be " +
    "generated, so the resources would not compile."
)

def make_android_subpackage_build_content(
        srcs,
        java_package,
        maven_deps = [],
        annotated_deps = [],
        plugin_deps = [],
        android_manifest = "",
        consumer_proguard_specs = [],
        resource_files = [],
        jvm_level = AGP_DEFAULT_JVM_LEVEL,
        build_config_fields = []):
    """Generate `android/BUILD.bazel` content for a Flutter plugin spoke.

    Emits a `kt_android_library(name = "lib", ...)`, which the spoke's member
    lists under `exports` on Android. The spoke of a package with no Android
    sources or resources has no such package.

    Loaded lazily — Bazel only parses this file when an Android build
    analyses the member's `exports`. Non-Android workspaces never trigger
    it and don't pay the `@rules_android` / `@rules_kotlin` cost.

    `@rules_flutter//flutter/private/android:plugin_engine`, one target every
    plugin shares, gives the plugin's Kotlin/Java source access to
    the FlutterPlugin SPI on the compile classpath. It is `neverlink`, as
    Gradle gives a plugin the embedding with `compileOnly`: the app
    packages its own engine, of each ABI of
    `--@rules_android//flags:android_platforms`. The plugin's is the
    arm64 one whatever the app's ABI, since Java bytecode is
    ABI-independent, and packaged it would put an arm64 engine in an x64
    APK. The engine also exports the embedding's
    androidx dependencies (see `_ANDROIDX_EMBEDDING_DEPS` in
    `flutter/android.bzl`), so a plugin whose `build.gradle` declares no
    dependencies still compiles against `NotificationCompat` & co. —
    exactly the compile classpath Gradle gives it via the
    `io.flutter:flutter_embedding_*` POM.

    BuildConfig.java is generated from the plugin's `java_package`. Many
    Flutter plugins reference `BuildConfig.DEBUG`, which Gradle synthesizes
    automatically; rules_android does not. `android_build_config` emits it
    into the library's `srcs`, as Gradle compiles it with the module, with `DEBUG` and `BUILD_TYPE` as Gradle's would be in the build's mode
    (debug: true and `debug`, profile: true and `profile`, release: false
    and `release`), and the fields the plugin's Gradle build adds.

    Args:
        srcs: The labels of the plugin's Kotlin and Java sources, below
            `android/src/main`.
        java_package: The plugin's Android namespace — resolved the way
            AGP resolves it (`android.namespace` in `build.gradle(.kts)`,
            else the manifest's `package` attribute), falling back to
            `flutter.plugin.platforms.android.package` from the spoke's
            pubspec.yaml. Used as `custom_package` on the
            `kt_android_library` so the generated `R` and `BuildConfig`
            classes land in the package the plugin's sources expect.
        maven_deps: The plugin's Maven dependencies as declared in its
            `build.gradle*`: dicts with `kind` (`"deps"`, `"compile_only"`,
            `"runtime"`), `coordinate` (`group:artifact`), `version` (string
            or None) and `line`. When non-empty the generated library depends
            on the artifacts `@rules_flutter_maven` resolved. One it lacks is
            left out, so that the application's `flutter_android_plugin_libs`
            reports it, by name, with the rest the app needs, rather than
            Bazel failing on a label that does not exist.
        annotated_deps: Labels of `@rules_flutter_maven` artifacts the root's
            `flutter_pub.annotation` adds to the library's `deps`, for what
            the plugin's Gradle build declares in a form the reader does not
            read.
        plugin_deps: Labels of the Android libraries of the other plugins
            the plugin's pubspec.yaml or Gradle build depends on.
        android_manifest: The label of the plugin's
            `android/src/main/AndroidManifest.xml` if it ships one, or
            empty. When set, the generated `kt_android_library` declares
            `manifest = ...` so `android_binary`'s manifest merger
            (`ManifestMerger2`) picks the plugin's `<activity>` /
            `<service>` / `<uses-permission>` / etc. entries up
            transitively — same shape AGP uses inside `flutter build apk`.
        consumer_proguard_specs: The labels of the ProGuard / R8 keep-rule files
            the plugin declared via `consumerProguardFiles` in its
            `build.gradle`. Threaded through as `proguard_specs = [...]`
            on the generated `kt_android_library`; rules_android
            propagates them transitively to the consuming
            `android_binary`'s R8 invocation, mirroring AGP's
            `consumerProguardFiles` flow.
        resource_files: The labels of the resources the plugin ships at
            `android/src/main/res/`. Compiled via `resource_files` so the
            plugin's `R` class is generated against `java_package` and
            the resources merge into the consuming APK.
        jvm_level: The Java major version the plugin's Gradle build compiles
            its Java and Kotlin at (`parse_gradle_jvm_level`). The library's
            `kotlinc_opts` sets it as the `jvm_target` of both halves.
        build_config_fields: The fields the plugin's Gradle build adds to its
            `BuildConfig` (`parse_gradle_build_config_fields`).

    Returns:
        Generated BUILD content as a string.
    """
    has_resources = bool(resource_files)
    if has_resources and not java_package:
        # The repository writes `make_android_failing_build_content` instead.
        fail(NO_NAMESPACE_MESSAGE)

    # A plugin's Android directory can hold resources and no code.
    srcs_attr = _format_label_list_literal(srcs)

    custom_package_arg = ""
    if java_package:
        custom_package_arg = "    custom_package = %s,\n" % repr(java_package)

    # `manifest = "..."` lets `android_binary`'s `ManifestMerger2` pick
    # up the plugin's `<activity>` / `<service>` / `<uses-permission>`
    # / etc. entries transitively — same shape AGP uses inside
    # `flutter build apk`. `exports_manifest = 1` is required because
    # rules_android's `android_library` defaults to `no` (AGP defaults
    # to yes); without it, the library's manifest is parsed for itself
    # but never contributed to the binary's merger inputs.
    #
    # rules_android additionally requires *some* manifest whenever
    # `resource_files` is set. AGP treats a missing library manifest as
    # an empty one, so for a res-bearing plugin that ships no manifest
    # we synthesize the equivalent (namespaced, contributing nothing to
    # the merger — hence no `exports_manifest`).
    manifest_arg = ""
    synthesized_manifest = ""
    write_file_load = ""
    if android_manifest:
        manifest_arg = "    manifest = %s,\n    exports_manifest = 1,\n" % repr(android_manifest)
    elif has_resources:
        manifest_arg = '    manifest = ":_manifest",\n'
        write_file_load = 'load("@bazel_skylib//rules:write_file.bzl", "write_file")\n'
        synthesized_manifest = """
# Minimal manifest for resource processing. AGP treats a missing library
# manifest as an empty one; rules_android requires an explicit file when
# resource_files is set.
write_file(
    name = "_manifest",
    out = "_manifest/AndroidManifest.xml",
    content = [
        '<manifest xmlns:android="http://schemas.android.com/apk/res/android"',
        '    package="{pkg}">',
        "</manifest>",
        "",
    ],
    newline = "unix",
)
""".format(pkg = java_package)

    # Resources are compiled into the library so the plugin's `R` class
    # resolves at compile time and the resources merge into the consuming
    # APK.
    resource_files_arg = ""
    if has_resources:
        resource_files_arg = "    resource_files = %s,\n" % _format_label_list_literal(resource_files)

    # `proguard_specs = [...]` lets `android_binary`'s R8 step pick up
    # the plugin's keep rules transitively — same shape AGP uses for
    # `consumerProguardFiles`.
    proguard_specs_arg = ""
    if consumer_proguard_specs:
        spec_lines = ", ".join([repr(path) for path in consumer_proguard_specs])
        proguard_specs_arg = "    proguard_specs = [%s],\n" % spec_lines

    # The dep every plugin spoke gets: the engine, which carries the
    # FlutterPlugin SPI plus the embedding's androidx compile classpath
    # via its exports. The plugin's own Maven
    # artifacts come from `@rules_flutter_maven`, checked by the application
    # that links this library (see `flutter_android_plugin_libs`).
    deps_expr = '["@rules_flutter//flutter/private/android:plugin_engine"]'
    maven_loads = ""
    maven_call = ""
    compile_only_target = ""
    runtime_deps_arg = ""
    if maven_deps:
        maven_loads = (
            'load("@flutter_pub_android_maven//:resolved.bzl", "RESOLVED")\n' +
            'load("@rules_android//android:rules.bzl", "android_library")\n' +
            'load("@rules_flutter//flutter/private:generated_repos.bzl", "maven_labels")\n'
        )
        maven_call = """
# The artifacts this plugin's Gradle build declares that @rules_flutter_maven
# has. An application that links the plugin fails, naming every one it lacks
# or has too low, before this library is built (`flutter_android_plugin_libs`).
_maven = maven_labels({declared}, RESOLVED)
""".format(declared = repr(maven_deps))
        deps_expr += " + _maven.deps"
        if [d for d in maven_deps if d["kind"] == "compile_only"]:
            deps_expr += ' + [":_compile_only"]'
            compile_only_target = """
# The plugin's compileOnly / provided dependencies: on its compile classpath,
# not in the APK.
android_library(
    name = "_compile_only",
    neverlink = True,
    exports = _maven.compile_only,
    visibility = ["//visibility:private"],
)
"""
        if [d for d in maven_deps if d["kind"] == "runtime"]:
            runtime_deps_arg = "    runtime_deps = _maven.runtime_deps,\n"

    if annotated_deps:
        deps_expr += " + " + repr(annotated_deps)

    # The Android libraries of the other plugins this one's pubspec.yaml
    # depends on, or its Gradle build (`api project(":x")`).
    if plugin_deps:
        deps_expr += " + " + repr(plugin_deps)

    # BuildConfig.java stub — Gradle generates this implicitly per
    # plugin's namespace. rules_android does not, so we hand-emit one.
    bc_package = java_package if java_package else "_unknown"

    return """\
{maven_loads}{write_file_load}load("@rules_flutter//flutter/private:generated_repos.bzl", "android_build_config")
load("@rules_kotlin//kotlin:android.bzl", "kt_android_library")
load("@rules_kotlin//kotlin:core.bzl", "kt_kotlinc_options")
{maven_call}
# BuildConfig for the plugin's namespace, which Gradle generates and compiles
# with the module's sources, and rules_android does not. DEBUG and
# BUILD_TYPE follow the build mode; the fields are the Gradle build's
# `buildConfigField`s.
android_build_config(
    name = "_build_config",
    package = "{bc_package}",{build_config_fields}
)

# The Java level the plugin's Gradle build compiles at, as Gradle does: rules_kotlin
# compiles the Kotlin, and the Java with -source/-target, at this jvm_target.
kt_kotlinc_options(
    name = "_kotlinc_options",
    jvm_target = "{jvm_target}",
)
{synthesized_manifest}{compile_only_target}
kt_android_library(
    name = "lib",
    srcs = {srcs} + [":_build_config"],
{custom_package}    kotlinc_opts = ":_kotlinc_options",
{manifest}{resource_files}{proguard_specs}{runtime_deps}    visibility = ["//visibility:public"],
    deps = {deps},
)
""".format(
        jvm_target = kotlinc_jvm_target(jvm_level),
        srcs = srcs_attr,
        custom_package = custom_package_arg,
        manifest = manifest_arg,
        resource_files = resource_files_arg,
        proguard_specs = proguard_specs_arg,
        deps = deps_expr,
        maven_loads = maven_loads,
        maven_call = maven_call,
        compile_only_target = compile_only_target,
        runtime_deps = runtime_deps_arg,
        bc_package = bc_package,
        build_config_fields = "\n    fields = %s," % repr(build_config_fields) if build_config_fields else "",
        synthesized_manifest = synthesized_manifest,
        write_file_load = write_file_load,
    )

_LANGUAGE_VERSION_PLACEHOLDER = "{LANGUAGE_VERSION}"
_DEPS_PLACEHOLDER = "{DEPS}"

# Where an overlay states its package's licence: the `license_file` attribute
# line the generated spokes' `dart_package_metadata` carries, or nothing for a
# package with none.
_LICENSE_PLACEHOLDER = "{LICENSE}"

# The prefixes a repository label of another package takes in an overlay
# template. Finding one means the template names a sibling package by hand.
_HUB_DEP_PREFIXES = ["@flutter_pub__", "@flutter_pub_lib__"]

# The placeholder that named the hub, when each hub had repositories of its own.
# There is one repository per package for the whole build now.
_REMOVED_HUB_PLACEHOLDER = "{HUB_NAME}"

def removed_hub_placeholder_error(tpl):
    """The error for an overlay template that still writes `{HUB_NAME}`.

    Args:
        tpl: The template's path, for the message.

    Returns:
        The message.
    """
    return (
        "overlay template {tpl} writes `{HUB_NAME}`, which is gone: " +
        "packages are one repository per build, not one per hub. " +
        "Name dependencies with `{DEPS}`."
    ).replace("{tpl}", tpl)

def has_removed_hub_placeholder(content):
    """Whether an overlay template writes the removed `{HUB_NAME}` placeholder.

    Args:
        content: Raw template text.

    Returns:
        True when it does.
    """
    return _REMOVED_HUB_PLACEHOLDER in content

def find_hardcoded_language_version(content):
    """Return the literal language version an overlay spells out, or `""`.

    A package's `environment.sdk` is the only place its language version is
    declared; the spoke derives from it and substitutes
    `{LANGUAGE_VERSION}`. A template that writes the version out instead is a
    second declaration of the same fact, and the one that wins — the overlay
    replaces generated content wholesale. The two then drift silently,
    because the overlay ladder is version-ranged: `flutter/ext/objective_c/9/` serves
    every 9.x, so a release that raises the SDK floor keeps the old literal.

    Args:
        content: Raw template text, before substitution.

    Returns:
        The offending literal (e.g. `"3.3"`), or `""` when the template
        either uses the placeholder or declares no language version.
    """
    marker = "language_version"
    idx = content.find(marker)
    for _ in range(len(content)):
        if idx == -1:
            return ""
        rest = content[idx + len(marker):].lstrip(" ")
        if rest.startswith("="):
            value = rest[1:].lstrip(" ")
            if value.startswith('"'):
                end = value.find('"', 1)
                if end > 0:
                    literal = value[1:end]
                    if literal != _LANGUAGE_VERSION_PLACEHOLDER:
                        return literal
        idx = content.find(marker, idx + len(marker))
    return ""

def find_hardcoded_hub_dep(content):
    """Return the first hand-written sibling-spoke label an overlay names, or `""`.

    A package's dependencies are declared once, by its own pubspec, and the
    spoke derives the Bazel labels from it — intersected with the lock, so a
    generated spoke can never name a repo the hub did not create. An overlay
    that spells the list out instead declares the same fact twice, and this
    copy wins, because an overlay replaces generated content wholesale.

    The two then drift on the package's next release, and the drift is not
    a stale-but-working list: `objective_c` 9.5.0 dropped `native_toolchain_c`
    from `dependencies` (its build hook stopped using it), so the lock stopped
    carrying that package, while `flutter/ext/objective_c/9/` — one directory for the
    whole major — kept asking for `@<hub>__native_toolchain_c`. The build died
    on an unknown repo naming neither `objective_c` nor the overlay.

    Args:
        content: Raw template text, before substitution.

    Returns:
        The offending label (e.g. `"@flutter_pub__ffi//:ffi"`), or `""`.
    """
    idx = -1
    for prefix in _HUB_DEP_PREFIXES:
        found = content.find(prefix)
        if found != -1 and (idx == -1 or found < idx):
            idx = found
    if idx == -1:
        return ""
    end = content.find('"', idx)
    return content[idx:end] if end > 0 else content[idx:]

def render_overlay_deps(dep_labels):
    """Render `dep_labels` as the body of an overlay's `deps = [...]`.

    Emits one quoted, comma-terminated label per line at the eight-space
    indent a template's `deps = [` block sits at, so the substituted BUILD
    file comes out buildifier-clean.

    Args:
        dep_labels: Fully-qualified labels, in the order they should appear.

    Returns:
        The list body, without the enclosing brackets.
    """
    return "\n        ".join(['"%s",' % label for label in dep_labels])

def apply_overlay_substitutions(content, package_name, version, language_version, deps, license_file = ""):
    """Fill an overlay template's placeholders.

    Args:
        content: Raw template text.
        package_name: Value for `{PKG}`.
        version: Value for `{VERSION}`.
        language_version: Value for `{LANGUAGE_VERSION}`, derived from the
            package's own pubspec.
        deps: Rendered list body for `{DEPS}` (see `render_overlay_deps`),
            derived from the same pubspec-and-lock intersection a generated
            spoke uses.
        license_file: The package's `NOTICES` or `LICENSE` (`find_pub_license_file`)
            for `{LICENSE}`, which becomes the `license_file` line of the
            overlay's `dart_package_metadata`, or nothing.

    Returns:
        The substituted content.
    """
    if license_file:
        content = content.replace(_LICENSE_PLACEHOLDER, 'license_file = "{}",'.format(license_file))
    else:
        content = content.replace("    " + _LICENSE_PLACEHOLDER + "\n", "").replace(_LICENSE_PLACEHOLDER, "")
    return content.replace(
        "{PKG}",
        package_name,
    ).replace(
        "{VERSION}",
        version,
    ).replace(
        _LANGUAGE_VERSION_PLACEHOLDER,
        language_version,
    ).replace(
        _DEPS_PLACEHOLDER,
        deps,
    )

def overlay_version_folders(version):
    """The overlay folders to try for a pub version, most specific first.

    Args:
      version: the pub version, e.g. `0.8.13+13` or `2.4.0-beta.1`.

    Returns:
      The version itself, `<major>.<minor>`, `<major>`, then `""` for the
      bare folder, each present only when the version has that many parts.
      A `+build` suffix is ignored: `0.8.13+13` tries `0.8.13/` first. A
      pre-release is not its release, so `2.4.0-beta.1` tries
      `2.4.0-beta.1/` and then `2.4/`, never `2.4.0/`.
    """
    release = version.split("+")[0]
    parts = release.split("-")[0].split(".")
    candidates = []
    if len(parts) >= 3:
        candidates.append(release)
    if len(parts) >= 2:
        candidates.append("{}.{}".format(parts[0], parts[1]))
    if len(parts) >= 1:
        candidates.append(parts[0])
    candidates.append("")
    return candidates

def _resolve_overlay_template(ctx, overlay_root_label, package_name, version, language_version, dep_labels, relpath, guard_hub_deps = False, license_file = ""):
    """Look up an overlay template at `<root>/<package>/<version-ladder>/<relpath>`.

    Walks the version-specificity ladder
    `<major>.<minor>.<patch>/`, `<major>.<minor>/`, `<major>/`, bare
    `<package>/`, and returns the templated content (with
    `{PKG}`, `{VERSION}`, `{LANGUAGE_VERSION}` and `{DEPS}` substitutions
    applied) on first match. Returns empty string when no template is found.

    `dep_labels` is a function of no arguments, giving the labels of the
    libraries the package's own pubspec resolves to,
    which `{DEPS}` expands into. `guard_hub_deps` rejects a template that
    hand-writes those labels instead — see `find_hardcoded_hub_dep`. Only the
    top-level BUILD sets it: `{DEPS}` is a Dart dependency list, so it is not
    the right substitute for a sibling label in an `android/` sub-package. It
    also requires `{LICENSE}`, the package's licence, which a template that
    leaves it out would drop from every program's `NOTICES`.

    Currently called for two relpaths:

    * `BUILD.bazel.tpl` — the spoke's top-level BUILD that fully
      replaces the auto-generated content.
    * `android/BUILD.bazel.tpl` — the Android sub-package BUILD,
      replacing the empty-stub `kt_android_library(srcs=[])` that
      otherwise fires when a top-level overlay short-circuits the
      regular auto-gen path. Plugins whose Android side needs real
      sources, or Maven deps the Gradle script declares in a form
      rules_flutter cannot read, ship this alongside the top-level
      overlay.
    """
    root = ctx.path(overlay_root_label).dirname
    pkg_dir = root.get_child(package_name)

    # Every path looked for is watched, found or not: an overlay written
    # later, which is when its author finds out they need one, or one that is
    # more specific than the one in use, must make the next build fetch this
    # repository again. Reading a template watches that template only.
    ctx.watch(pkg_dir)
    if not pkg_dir.exists:
        return ""

    candidates = overlay_version_folders(version)

    relpath_parts = relpath.split("/")
    for candidate in candidates:
        tpl = pkg_dir.get_child(candidate) if candidate else pkg_dir
        for part in relpath_parts:
            tpl = tpl.get_child(part)
        ctx.watch(tpl)
        if tpl.exists:
            content = ctx.read(tpl)
            if has_removed_hub_placeholder(content):
                fail(removed_hub_placeholder_error(str(tpl)))
            hardcoded_dep = find_hardcoded_hub_dep(content) if guard_hub_deps else ""
            if hardcoded_dep:
                fail((
                    "overlay template {tpl} hand-writes the dependency " +
                    "`{dep}`.\n" +
                    "A package's dependencies are declared once, by its own " +
                    "pubspec; the spoke derives the labels from it — " +
                    "intersected with the lock, so it can never name a repo " +
                    "the hub did not create. Listing them here declares the " +
                    "same fact twice, and this copy wins, because an overlay " +
                    "replaces generated content wholesale. Because the " +
                    "overlay ladder is version-ranged, a release that changes " +
                    "the package's dependencies then fails on an unknown " +
                    "repo that names neither the package nor this file.\n" +
                    "Write `deps = [\n        {placeholder}\n    ],` instead."
                ).format(
                    tpl = str(tpl),
                    dep = hardcoded_dep,
                    placeholder = _DEPS_PLACEHOLDER,
                ))
            if guard_hub_deps and _LICENSE_PLACEHOLDER not in content:
                fail((
                    "overlay template {tpl} does not write {placeholder}.\n" +
                    "A package's licence is a fact of its files, which the spoke " +
                    "finds; an overlay replaces generated content wholesale, so " +
                    "without the placeholder the package's licence is missing " +
                    "from the `NOTICES` of every program that uses it.\n" +
                    "Write {placeholder} on its own line among the attributes of its `dart_package_metadata`."
                ).format(tpl = str(tpl), placeholder = _LICENSE_PLACEHOLDER))
            hardcoded = find_hardcoded_language_version(content)
            if hardcoded:
                fail((
                    "overlay template {tpl} sets language_version = \"{value}\".\n" +
                    "A package's language version is declared once, by its own " +
                    "pubspec `environment.sdk`; the spoke derives it and fills in " +
                    "{placeholder}. Spelling it out here declares the same fact " +
                    "twice, and this copy wins — an overlay replaces generated " +
                    "content wholesale. Because the overlay ladder is " +
                    "version-ranged, the two then drift without a build error.\n" +
                    "Write `language_version = \"{placeholder}\"` instead."
                ).format(
                    tpl = str(tpl),
                    value = hardcoded,
                    placeholder = _LANGUAGE_VERSION_PLACEHOLDER,
                ))
            return apply_overlay_substitutions(
                content = content,
                package_name = package_name,
                version = version,
                language_version = language_version,
                deps = render_overlay_deps(dep_labels()),
                license_file = license_file,
            )
    return ""

def _resolve_overlay(ctx, overlay_root_label, package_name, version, language_version, dep_labels, license_file):
    """Resolve the top-level BUILD.bazel.tpl overlay.

    Equivalent to `_resolve_overlay_template(..., "BUILD.bazel.tpl")`.
    Kept as a separate helper because the top-level lookup is the most
    common call shape; consumers wanting the Android sub-package
    template call `_resolve_overlay_template` directly.
    """
    return _resolve_overlay_template(
        ctx,
        overlay_root_label,
        package_name,
        version,
        language_version,
        dep_labels,
        "BUILD.bazel.tpl",
        guard_hub_deps = True,
        license_file = license_file,
    )

def _repo_metadata(ctx, pkg, others = None, linked = False, refused = False):
    """The repository's `repo_metadata`: reproducible when it reads only pinned files.

    A package whose files are a files repository's, named by label, is: it
    reads only that repository, which is pinned and watched, and its
    attributes. It is not when its files are links, into this output base's
    files repository (an overlay, which names them by path: `linked`) or to
    a directory outside Bazel's control (a `path` package, a framework
    source), nor when it names a file of such a package (`others`); a cached
    copy would link into another output base, or miss a change to the
    directory. Nor is it when rules_dart's reader refuses the pubspec
    (`refused`), which may be this host's refusal (no Dart SDK).
    """
    local = pkg.local or (others != None and others.local())
    return ctx.repo_metadata(reproducible = not (local or linked or refused))

def _fetched_files(ctx, files):
    """The `_package_files` of a package whose files are the files repository `files` roots.

    Its whole tree is watched: everything the repository reads of it, a
    listing or a file's existence among them, is recorded, so a cached copy
    is checked against it.
    """
    root = ctx.path(files).dirname
    ctx.watch_tree(root)
    return _package_files(ctx.attr.package_name, root, str(files).removesuffix(files.name), None, False)

def _local_files(ctx):
    """The `_package_files` of a local package, linked into this repository, `android/` a level down."""
    return _package_files(ctx.attr.package_name, ctx.path("."), ":", "", True)

def _link_package_files(ctx):
    """Links the package's files, held by the repository `files` names, into this one, for an overlay.

    An overlay is a BUILD file that names the package's files by path, as
    its own: they are linked in for it.

    `android/` is a directory of this repository with its entries linked,
    because the repository writes its `android/BUILD.bazel` there. A `BUILD`
    file the package ships in `android/` is not linked, for the same reason.

    Returns:
        The load statement the repository's BUILD file begins with, which
        makes Bazel set up the files repository before the links are read
        through: a vendored repository is never fetched again.
    """
    if not ctx.attr.files:
        fail((
            "package {name} (@{repo}) has no files: it is given no repository of them (`files`), " +
            "and is neither a `path` package (`directory`) nor of a framework source (`framework_json`). " +
            "A Flutter SDK package's files are its SDK's: `packages/{name}` of its Flutter release, " +
            "or of its framework."
        ).format(name = ctx.attr.package_name, repo = ctx.name))
    prelude = link_pub_files(ctx, ctx.attr.files, written = _WRITTEN)
    android = ctx.path(ctx.attr.files).dirname.get_child("android")
    if android.is_dir:
        # Unwatched: `link_pub_files` watches the files repository's whole
        # tree, this directory included.
        for entry in android.readdir(watch = "no"):
            if entry.basename not in ("BUILD", "BUILD.bazel"):
                ctx.symlink(entry, "android/" + entry.basename)
    return prelude

# What of a package's directory its build reads besides `pubspec.yaml`, its
# `android/` and what its pubspec lists: pub's (rules_dart links the same) and
# the Apple, Linux and Windows plugin sources. `android/` is linked a level
# down (`_local_package_entries`).
_LOCAL_PACKAGE_ENTRIES = ["lib", "hook", "LICENSE", "NOTICES", "ios", "macos", "darwin", "linux", "windows"]

def _is_tool_output(name):
    """Whether a name under `android/` is Gradle's or an IDE's, not the package's."""
    return name.startswith(".") or name in ("build", "local.properties")

def _local_package_entries(ctx, directory, problems):
    """What of a local package's directory its build reads, besides its pubspec.

    The pubspec, already linked, says which directories its assets, fonts,
    shaders and licenses are in. `android/` is a real directory of the
    repository with its entries linked, because the repository writes its
    `android/BUILD.bazel` there; its listing is watched, so an added entry
    fetches the repository again. A directory the repository cannot link in
    is added to `problems`, and left out.
    """
    listed = []
    read = read_pubspec(ctx, ctx.attr.package_name, ctx.attr.version)

    # A pubspec pub refuses lists nothing: the repository says why the package
    # cannot be built (`_flutter_pub_package_impl`).
    if not read.error:
        assets = flutter_assets_block(read.pubspec.fields)
        listed += [a.path for a in assets.assets] + [s.path for s in assets.shaders]
        listed += [font.asset for family in assets.fonts for font in family.fonts]
        listed += flutter_licenses_block(read.pubspec.fields)
    entries = {e: True for e in _LOCAL_PACKAGE_ENTRIES}
    for path in listed:
        top = path.replace("\\", "/").split("/")[0]

        # `android/` is linked a level down, below the directory written here.
        if top != "android" and top in NEVER_LINKED + _WRITTEN:
            problems.append(("package {}: its pubspec lists {}, but rules_flutter's repository for the package " +
                             "writes its own {} there, so it cannot link the package's in.").format(ctx.attr.package_name, repr(path), repr(top)))
            continue
        if top and top not in (".", "..", "android", "pubspec.yaml"):
            entries[top] = True
    android = ctx.path(directory).get_child("android")
    if android.is_dir:
        for child in android.readdir(watch = "yes"):
            if not _is_tool_output(child.basename):
                entries["android/" + child.basename] = True
    return entries.keys()

def fetch_local_package(ctx, directory, problems):
    """Links a `path` package's directory as the repository's package source.

    The pubspec first, which says what else of the directory the package
    reads; then that.

    Args:
        ctx: The `repository_ctx`.
        directory: The package's directory, a `path`.
        problems: What keeps the package from being built, added to.

    Returns:
        None, or why the directory cannot serve the package at all: it is not
        there, has no pubspec or has a Bazel build of its own. Nothing past
        the pubspec is linked then.
    """
    refusal = link_pub_path(ctx, directory, ["pubspec.yaml"])
    if not refusal and not ctx.path("pubspec.yaml").exists:
        # A directory an uninitialized submodule left, say: nothing to build from.
        refusal = (
            "{} has no pubspec.yaml. The lock lists the package by path; check it out there, " +
            "or name it in `resolve` or `ignored` instead."
        ).format(directory)
    if not refusal:
        refusal = link_pub_path(ctx, directory, _local_package_entries(ctx, directory, problems))
    return "package {}: {}".format(ctx.attr.package_name, refusal) if refusal else None

def package_fetched(ctx, fetched):
    """What the package is: its version, and its source.

    What rules_dart's `pub` states for the same lock entry, so a program
    reaching both fetchers' copies of one package takes them for one. A hosted
    or git package's version and source are what its files repository records
    it fetched (`pub_files_fetched`), never facts passed beside it, which could
    describe bytes never fetched. A path package's source is the directory it
    is built from, named by its lock and the lock's path to it
    (`pub_lock_path_source`). A Flutter SDK package, whose files repository records
    nothing, and a package of a framework source have none: rules_dart's `pub`
    never fetches one, so no second copy has to match.

    Args:
        ctx: A `flutter_pub_package`'s `repository_ctx`.
        fetched: What its files repository records it fetched, as
            `pub_files_fetched` returns it, or None.

    Returns:
        `struct(version, source)`: the source as `pub_package_identity` takes
        it, None for a package with none. A path package's is rules_dart's
        `pub_lock_path_source`: its directory by its repository, or, outside
        any, where it is on this machine.
    """
    attr = ctx.attr
    if fetched == None:
        if attr.lock == None:
            return struct(version = attr.version, source = None)
        return struct(version = attr.version, source = pub_lock_path_source(ctx, attr.lock, attr.path))
    if fetched.package_name != attr.package_name:
        fail("package {}: its files repository fetched package {} {}.".format(attr.package_name, fetched.package_name, fetched.version))
    if attr.version:
        fail("package {}: `version` is set, and a hosted or git package's version is the one its files repository fetched ({}).".format(attr.package_name, fetched.version))
    return struct(version = fetched.version, source = fetched.source)

def write_android_build(ctx, prelude, content):
    """Write the `android/BUILD.bazel` of a plugin: `content` after the load of the files repository.

    An overlay's globs read through the same links as its root BUILD file's,
    so a vendored repository, never fetched again, needs the same load first
    (`prelude`); a generated one names the files by label and has none.
    """
    ctx.file("android/BUILD.bazel", prelude + content)

def _write_unbuildable(ctx, pkg, identity, version, pubspec_dependencies, message, others = None, refused = False):
    """Writes the source repository of a package whose own content rules_flutter cannot build.

    Its target fails at analysis with `message` when a build uses it. The
    package keeps its place in the libraries' plan: its pubspec's
    dependencies are recorded, and it is a member like any other, so a
    dependency cycle it is in is planned as it would be. `others` and
    `refused` are as `_repo_metadata` takes them.
    """
    ctx.file("BUILD.bazel", identity.loads + FAILING_TARGETS_LOAD + failing_targets([ctx.attr.package_name], message) + identity.target)
    ctx.file(MEMBER_FILE, json.encode({"kind": MEMBER_DART, "material_icons": False, "android_lib": False}))
    write_pubspec_dependencies(ctx, pubspec_dependencies)
    _write_maven_deps(ctx, pkg, version, [], [], "")
    return _repo_metadata(ctx, pkg, others, refused = refused)

def _write_stub(ctx, message):
    """Writes the source repository of a Flutter SDK package its SDK cannot supply.

    Its target fails at analysis with `message` when a build uses it, and
    the records every source repository has are empty: no dependencies, and
    no Maven dependencies for the Android data of the build, which reads every
    package's. Its library is that target, whatever cycle it is in.
    """
    write_failing_build(ctx, [ctx.attr.package_name], message)
    ctx.file(MEMBER_FILE, json.encode({"kind": MEMBER_STUB, "material_icons": False, "android_lib": False}))
    write_pubspec_dependencies(ctx, [])
    _write_maven_deps(ctx, None, ctx.attr.version, [], [], "")

def _flutter_pub_package_impl(ctx):
    build_prelude = ""
    fetched = None
    others = _other_packages(ctx)
    refusal = None

    # What of the package's own content keeps it from being built: its
    # target fails with the first, when a build uses it, and the repository
    # still fetches (`bazel fetch --all`), as the package may be one no
    # target uses.
    problems = []
    if ctx.attr.unusable:
        _write_stub(ctx, ctx.attr.unusable)
        return ctx.repo_metadata(reproducible = True)
    if ctx.attr.framework_json:
        unusable = unusable_message(ctx) or link_framework_package(ctx, ctx.attr.package_name, written = _WRITTEN)
        if unusable:
            _write_stub(ctx, unusable)

            # What it read is the user's framework source.
            return ctx.repo_metadata(reproducible = False)
        pkg = _local_files(ctx)
    elif ctx.attr.lock:
        # The directory the lock names, wherever it is, found as pub finds it.
        refusal = fetch_local_package(ctx, pub_lock_path_directory(ctx, ctx.attr.lock, ctx.attr.path), problems)
        pkg = _local_files(ctx)
    else:
        # A hosted, git or Flutter SDK package: its files are another
        # repository's, named by label.
        if not ctx.attr.files:
            fail((
                "package {name} (@{repo}) has no files: it is given no repository of them (`files`), " +
                "and is neither a `path` package (`directory`) nor of a framework source (`framework_json`). " +
                "A Flutter SDK package's files are its SDK's: `packages/{name}` of its Flutter release, " +
                "or of its framework."
            ).format(name = ctx.attr.package_name, repo = ctx.name))
        pkg = _fetched_files(ctx, ctx.attr.files)
        fetched = pub_files_fetched(ctx, ctx.attr.files)
    package = package_fetched(ctx, fetched)
    version = package.version
    identity = pub_package_identity(package.source)
    if identity.repo_file:
        ctx.file("REPO.bazel", identity.repo_file)
    if refusal:
        return _write_unbuildable(ctx, pkg, identity, version, [], refusal)

    # Pub's own reading of the pubspec. A package pub would refuse (malformed
    # YAML, a `name` that is not this package's, a dependency or constraint of
    # the wrong type) still fetches, as the package may be one no target uses:
    # its target fails at analysis with pub's words, naming the package. Its
    # dependencies are unknown, so it has none.
    #
    # What a Flutter SDK package needs of the hosted packages must be what the
    # build uses, so the reader compares its constraints with their versions.
    sdk_index = read_index(ctx, ctx.attr.prefix) if ctx.attr.sdks else None
    read = read_pubspec(
        ctx,
        ctx.attr.package_name,
        version,
        locked_versions = locked_versions(sdk_index) if sdk_index else None,
        directory = None if pkg.local else pkg.root,
    )
    if read.error:
        return _write_unbuildable(ctx, pkg, identity, version, [], read.error, refused = True)
    pubspec = read.pubspec
    if sdk_index:
        # A package that does not fit fails only a build of its SDK, when
        # something uses it: every SDK's packages still fetch.
        misfit = dependency_constraint_message(sdk_index, ctx.attr.sdks, ctx.attr.package_name, pubspec.unsatisfied)
        if misfit:
            problems.append(misfit)
    pubspec_dependencies = pubspec.dependencies
    language_version = pubspec.language_version
    if problems:
        return _write_unbuildable(ctx, pkg, identity, version, pubspec_dependencies, problems[0])
    plugin_block = flutter_plugin_block(pubspec.fields, pubspec.flutter_minimum)
    manifest_errors = flutter_manifest_errors(pubspec.fields)
    if manifest_errors:
        return _write_unbuildable(ctx, pkg, identity, version, pubspec_dependencies, (
            "package {}: its pubspec.yaml has `flutter:` fonts, assets or shaders that `flutter build` refuses:\n  {}"
        ).format(ctx.attr.package_name, "\n  ".join(manifest_errors)))
    asset_block = flutter_assets_block(pubspec.fields)
    for asset in asset_block.assets:
        if asset.transformers:
            return _write_unbuildable(ctx, pkg, identity, version, pubspec_dependencies, (
                "package {}: its asset {} lists `transformers`, which rules_flutter does not run. " +
                "Bundling the file as it is would ship it untransformed under the transformed file's name."
            ).format(ctx.attr.package_name, repr(asset.path)))
    for shader in asset_block.shaders:
        if shader.transformers:
            return _write_unbuildable(ctx, pkg, identity, version, pubspec_dependencies, (
                "package {}: its shader {} lists `transformers`, which rules_flutter does not run. " +
                "Compiling the source as it is would ship a shader `flutter build` does not."
            ).format(ctx.attr.package_name, repr(shader.path)))
    license_file = find_pub_license_file(ctx, pkg.root)
    additional_licenses = _build_additional_licenses(pkg, ctx.attr.package_name, flutter_licenses_block(pubspec.fields), problems)

    # The names the pubspec depends on, for the libraries of the packages that
    # reach this one. Which of them the lock lists, and what that makes of
    # this package's dependency cycle, is for its library repository to say.
    write_pubspec_dependencies(ctx, pubspec_dependencies)

    # If the pubspec declares `uses-material-design: true`, the package's
    # library depends on @rules_flutter//flutter:material_icons so the bundled
    # font travels through the deps graph automatically — same channel
    # any other pub package's font flows through. Cross-package mismatch
    # (app says false, pub dep says true) becomes structurally impossible.
    # The library repository reads it from `MEMBER_FILE`.
    uses_material_icons = asset_block.uses_material_design

    # An overlay's own dependencies are the labels of the libraries of the
    # packages the pubspec names that the lock lists. Worked out only for a
    # package an overlay builds: the lock's index is read for no other.
    def dep_labels():
        index = read_index(ctx, ctx.attr.prefix)
        labels = [
            library_label(index, dep)
            for dep in sorted(pubspec_dependencies)
            if dep in index.built or dep in index.other
        ]
        return labels + (["@rules_flutter//flutter:material_icons"] if uses_material_icons else [])

    # Pre-compute the pub-asset attr inputs once. Used by either branch
    # below (plugin vs library).
    font_families = _font_families(ctx, pkg, others, asset_block.fonts, problems)
    flavors = flavor_restrictions(ctx.attr.package_name)
    bundle_paths = _bundle_paths()
    bundled_assets = _build_assets(pkg, others, ctx.attr.package_name, asset_block.assets, flavors, bundle_paths, problems)
    bundled_shaders = _build_shaders(pkg, others, ctx.attr.package_name, asset_block.shaders, flavors, bundle_paths, problems)
    if problems:
        return _write_unbuildable(ctx, pkg, identity, version, pubspec_dependencies, problems[0], others)

    # What the shaders may `#include`: the package's GLSL anywhere in it, since
    # an include can reach `../`, and the GLSL beside a shader of another
    # package.
    shader_includes = [
        pkg.label(f)
        for f in pkg.files_under("", [e.removeprefix(".") for e in _SHADER_SOURCE_EXTENSIONS])
    ] + bundled_shaders.includes if asset_block.shaders else []
    flavored = flavors.flavors()
    asset_flavors = {p: f for p, f in flavored.items() if p in bundled_assets.keys}
    shader_flavors = {p: f for p, f in flavored.items() if p in bundled_shaders.keys}
    has_asset_contributions = (
        bool(asset_block.fonts) or bool(asset_block.assets) or bool(asset_block.shaders)
    )

    # Computed once, before the branch: which generator runs depends on the
    # pubspec, but a build hook is a property of the package either way.
    # A build hook nothing replaces is recorded, not refused, as rules_dart's
    # pub spokes record it: the whole lock is materialised, packages nothing
    # depends on included, so the application that depends on it fails instead.
    hooks = classify_pub_hooks(
        has_build_hook = pkg.path("hook/build.dart").exists,
        has_link_hook = pkg.path("hook/link.dart").exists,
        build_hook_handled = bool(ctx.attr.code_assets) or ctx.attr.ignore_hook,
    )
    unreplaced_hook = hooks.unreplaced_hook

    # Try overlays first (user-supplied roots win over the bundled
    # `@rules_flutter//flutter/ext/` tree). On match, the overlay replaces
    # auto-generation entirely; the user takes responsibility for the
    # spoke's BUILD content.
    overlay_content = ""
    overlay_android_content = ""
    for overlay_label in ctx.attr.overlay_roots:
        overlay_content = _resolve_overlay(
            ctx,
            overlay_label,
            ctx.attr.package_name,
            version,
            language_version,
            dep_labels,
            license_file,
        )
        if overlay_content:
            # Look up the matching `android/BUILD.bazel.tpl` from the same
            # overlay root. Plugins whose Android side has real sources
            # ship one alongside the top-level BUILD; plugins that don't
            # leave it absent and the empty-stub fallback fires below.
            overlay_android_content = _resolve_overlay_template(
                ctx,
                overlay_label,
                ctx.attr.package_name,
                version,
                language_version,
                dep_labels,
                "android/BUILD.bazel.tpl",
            )
            break

    library_error = library_override_error(
        ctx.attr.package_name,
        ctx.attr.libraries,
        bool(overlay_content),
        plugin_block.platforms.keys() if plugin_block.present else None,
    )
    if library_error:
        fail(library_error)
    libraries = ctx.attr.libraries
    if overlay_content and ctx.attr.build_config_fields:
        fail((
            "flutter_pub.annotation(package = \"{pkg}\", build_config_fields = ...) gives " +
            "fields of the BuildConfig rules_flutter generates, and the plugin overlay of " +
            "{pkg} supplies its own targets. Remove the annotation."
        ).format(pkg = ctx.attr.package_name))
    if overlay_content and ctx.attr.android_deps:
        fail((
            "flutter_pub.annotation(package = \"{pkg}\") adds Android dependencies to the " +
            "library rules_flutter generates, and the plugin overlay of {pkg} supplies its " +
            "own targets. List those dependencies in the overlay's android/BUILD.bazel.tpl " +
            "and remove the annotation."
        ).format(pkg = ctx.attr.package_name))
    if overlay_content:
        # The overlay names the package's files by path, as its own: a
        # fetched package's are linked in for it.
        if not pkg.local:
            build_prelude = _link_package_files(ctx)

        # The overlay is the whole of the BUILD file, which the package's
        # identity joins, as it joins a generated one.
        ctx.file("BUILD.bazel", build_prelude + identity.loads + overlay_content + identity.target)
        ctx.file(MEMBER_FILE, json.encode({"kind": MEMBER_OVERLAY, "material_icons": False, "android_lib": False}))

        # When the overlay ships an `android/BUILD.bazel.tpl`, use it
        # verbatim: the overlay's own plugin target names its `:lib` as its
        # `exports` (audio_session declares Android sources and ships the
        # full sub-package; objective_c is pure Apple and ships none).
        #
        # An overlay's Android library still depends on the artifacts the
        # plugin's Gradle build declares, so they join the hub's Maven data
        # and its `maven_artifacts` block. Lines the parser cannot read are
        # what the overlay replaces, so they are not reported.
        overlay_maven_deps = []
        overlay_boms = []
        overlay_script = ""
        if overlay_android_content:
            overlay_parsed = _read_plugin_maven_deps(ctx, pkg)
            overlay_maven_deps = _maven_dep_dicts(overlay_parsed)
            overlay_boms = _bom_dicts(overlay_parsed)
            overlay_script = overlay_parsed.script
        _write_maven_deps(ctx, pkg, version, overlay_maven_deps, [], overlay_script, boms = overlay_boms)
        if overlay_android_content:
            write_android_build(ctx, build_prelude, overlay_android_content)
        return _repo_metadata(ctx, pkg, others, linked = True)

    if plugin_block.present:
        macos_info = plugin_block.platforms.get("macos", {})
        ios_info = plugin_block.platforms.get("ios", {})
        linux_info = plugin_block.platforms.get("linux", {})
        windows_info = plugin_block.platforms.get("windows", {})

        macos_shared_darwin = macos_info.get("sharedDarwinSource", False) if macos_info else False
        ios_shared_darwin = ios_info.get("sharedDarwinSource", False) if ios_info else False

        # A platform whose library the plugin's own build makes by means
        # rules_flutter does not run gets a stand-in for its library that
        # fails that platform's build; its sources are not compiled.
        #
        # A platform whose library the root's annotation replaces has neither:
        # the replacement is its library.
        unbuilt_native_code = {
            platform: message
            for platform, message in _detect_unbuilt_native_code(ctx, pkg, version, plugin_block, pubspec_dependencies).items()
            if platform not in libraries
        }

        # Each Apple platform with a plugin class has a library in the
        # plugin's Apple repository, built from its Package.swift or, without
        # one, from its CocoaPods source layout.
        apple_layouts = {}
        apple_privacy_manifests = {}
        for platform, info, shared_darwin in (("ios", ios_info, ios_shared_darwin), ("macos", macos_info, macos_shared_darwin)):
            if not info or not _builds_apple_library(ctx, pkg, platform, info) or platform in unbuilt_native_code:
                continue
            srcs_dirs = _detect_apple_source_dirs(pkg, ctx.attr.package_name, platform, shared_darwin)
            manifest_dir = _apple_manifest_dir(ctx, pkg, platform, shared_darwin)
            if not manifest_dir and not srcs_dirs:
                continue
            if platform in libraries:
                # The plugin's privacy manifest is still the plugin's.
                apple_privacy_manifests[platform] = _detect_apple_privacy_manifests(pkg, srcs_dirs)
                continue
            apple_layouts[platform] = {
                "include_dirs": [] if manifest_dir else _detect_apple_include_dirs(pkg, srcs_dirs, ctx.attr.package_name),
                "manifest_dir": manifest_dir,
                "srcs_dirs": [] if manifest_dir else srcs_dirs,
            }

            # A manifest that can compute its defines from what surrounds the
            # build, and sets some, is evaluated for each app
            # (`swiftpm_app_settings.bzl`).
            if manifest_dir:
                manifest = ctx.read(pkg.path(manifest_dir + "/Package.swift"))
                if find_manifest_computations(manifest) and find_swiftpm_build_settings(manifest):
                    apple_layouts[platform]["app_settings"] = True
            apple_privacy_manifests[platform] = _detect_apple_privacy_manifests(pkg, srcs_dirs)
        if apple_layouts:
            ctx.file(APPLE_PLUGIN_FILE, json.encode({"platforms": apple_layouts}))

        # Linux/Windows desktop sources: scan whenever pluginClass is
        # set on that platform. The plugin's own `linux/`/`windows/`
        # directory is the canonical location.
        linux_src_dir = ""
        windows_src_dir = ""
        if linux_info and linux_info.get("pluginClass", "") and "linux" not in unbuilt_native_code and "linux" not in libraries:
            linux_src_dir = _detect_desktop_source_dir(pkg, "linux")
        if windows_info and windows_info.get("pluginClass", "") and "windows" not in unbuilt_native_code and "windows" not in libraries:
            windows_src_dir = _detect_desktop_source_dir(pkg, "windows")
        linux_sources = _desktop_sources(pkg, linux_src_dir) if linux_src_dir else None
        windows_sources = _desktop_sources(pkg, windows_src_dir) if windows_src_dir else None
        linux_link = _read_desktop_link_libraries(ctx, pkg, "linux") if linux_src_dir else None
        windows_link = _read_desktop_link_libraries(ctx, pkg, "windows") if windows_src_dir else None

        # Android sources: scan when pluginClass is set on android.
        android_info = plugin_block.platforms.get("android", {})
        android_src_dir = ""
        android_java_package = ""
        android_gradle_maven = None
        android_manifest = ""
        android_consumer_proguard_specs = []
        android_has_resources = False
        android_native_build = unbuilt_native_code.get("android", "")
        android_unbuildable = ""
        if "android" in libraries:
            # The replacement is the plugin's Android library, with its own
            # dependencies; the Gradle build gives only the Maven group an
            # AAR of the plugin is published under.
            android_gradle_maven = _read_plugin_maven_deps(ctx, pkg)
        elif android_info and android_info.get("pluginClass", "") and not android_native_build:
            android_src_dir = _detect_android_source_dir(pkg)
            android_has_resources = _detect_android_resources(pkg)

            # Namespace resolution mirrors AGP (gradle `android.namespace`,
            # else the manifest `package` attribute). The pubspec's
            # `package` field locates the plugin class for the registrant;
            # it only stands in for the namespace when the plugin declares
            # none of its own.
            android_java_package = (
                _detect_android_namespace(ctx, pkg) or
                android_info.get("package", "") or
                ""
            )
            if android_src_dir or android_has_resources:
                # What keeps the library from being generated fails the
                # plugin's Android build, and no other platform's.
                android_unbuildable = _java_package_message(
                    ctx.attr.package_name,
                    "android/build.gradle(.kts), android/src/main/AndroidManifest.xml or pubspec.yaml",
                    android_java_package,
                )
                if android_has_resources and not android_java_package:
                    android_unbuildable = NO_NAMESPACE_MESSAGE
            if (android_src_dir or android_has_resources) and not android_unbuildable:
                android_gradle_maven = _read_plugin_maven_deps(ctx, pkg)
                android_manifest = _detect_android_manifest(pkg)
                proguard_problems = []
                android_consumer_proguard_specs = _detect_consumer_proguard_specs(ctx, pkg, proguard_problems)
                if proguard_problems:
                    android_unbuildable = proguard_problems[0]
                    android_gradle_maven = None

        build_content = make_flutter_member_build_content(
            name = ctx.attr.package_name,
            language_version = language_version,
            version = version,
            license_file = license_file,
            source = package.source,
            files = pkg.member_files,
            dependency_constraints = pubspec.constraints,
            code_assets = ctx.attr.code_assets,
            unreplaced_hook = unreplaced_hook,
            link_hook = hooks.link_hook,
            plugin_platforms = plugin_block.platforms,
            implements = plugin_block.implements,
            apple_libs = {
                platform: apple_library_label(ctx.attr.package_name, platform, ctx.attr.prefix)
                for platform in apple_layouts
            },
            apple_macos_privacy_manifests = [pkg.label(p) for p in apple_privacy_manifests.get("macos", [])],
            apple_ios_privacy_manifests = [pkg.label(p) for p in apple_privacy_manifests.get("ios", [])],
            linux_sources = linux_sources,
            windows_sources = windows_sources,
            fonts = font_families,
            assets = bundled_assets.labels,
            asset_platforms = bundled_assets.platforms,
            shaders = bundled_shaders.labels,
            shader_includes = shader_includes,
            bundle_paths = bundle_paths.paths(),
            other_package_files = bundled_assets.borrowed | bundled_shaders.borrowed,
            shader_platforms = bundled_shaders.platforms,
            additional_licenses = additional_licenses,
            asset_flavors = asset_flavors,
            shader_flavors = shader_flavors,
            linux_link = linux_link,
            windows_link = windows_link,
            has_android_lib = bool(android_src_dir or android_has_resources or android_native_build or "android" in libraries),
            android_group = (android_gradle_maven.group or "") if android_gradle_maven else "",
            libraries = libraries,
            unbuilt_native_code = {
                platform: message
                for platform, message in unbuilt_native_code.items()
                if platform != "android"
            },
        )
    elif has_asset_contributions or uses_material_icons or additional_licenses:
        # No plugin block, but the pubspec has flutter.fonts/assets/shaders (or
        # asks for the Material icon font). A Flutter member (rather than
        # rules_dart's) so the metadata propagates via
        # FlutterInfo.pub_fonts/pub_assets/pub_shaders to the consuming app's
        # bundle aggregator.
        build_content = make_flutter_member_build_content(
            name = ctx.attr.package_name,
            language_version = language_version,
            version = version,
            license_file = license_file,
            source = package.source,
            files = pkg.member_files,
            dependency_constraints = pubspec.constraints,
            code_assets = ctx.attr.code_assets,
            unreplaced_hook = unreplaced_hook,
            link_hook = hooks.link_hook,
            fonts = font_families,
            assets = bundled_assets.labels,
            asset_platforms = bundled_assets.platforms,
            shaders = bundled_shaders.labels,
            shader_includes = shader_includes,
            bundle_paths = bundle_paths.paths(),
            other_package_files = bundled_assets.borrowed | bundled_shaders.borrowed,
            shader_platforms = bundled_shaders.platforms,
            additional_licenses = additional_licenses,
            asset_flavors = asset_flavors,
            shader_flavors = shader_flavors,
        )
        android_src_dir = ""
        android_java_package = ""
        android_gradle_maven = None
        android_manifest = ""
        android_consumer_proguard_specs = []
        android_has_resources = False
        android_native_build = ""
        android_unbuildable = ""
    else:
        build_content = make_pub_member_build_content(
            name = ctx.attr.package_name,
            language_version = language_version,
            code_assets = ctx.attr.code_assets,
            unreplaced_hook = unreplaced_hook,
            link_hook = hooks.link_hook,
            version = version,
            license_file = license_file,
            source = package.source,
            files = pkg.member_files,
            dependency_constraints = pubspec.constraints,
        )
        android_src_dir = ""
        android_java_package = ""
        android_gradle_maven = None
        android_manifest = ""
        android_consumer_proguard_specs = []
        android_has_resources = False
        android_native_build = ""
        android_unbuildable = ""

    # The Android library's files, listed before anything is written: like
    # every file the package's BUILD files name, each must be one a label can
    # carry (`_file_name_problem`).
    android_srcs = [pkg.android_label(f) for f in pkg.files_under(android_src_dir, _ANDROID_SRC_EXTENSIONS)] if android_src_dir else []
    android_resource_files = [pkg.android_label(f) for f in pkg.files_under("android/src/main/res")] if android_has_resources else []
    unnameable = pkg.unnameable()
    if unnameable:
        return _write_unbuildable(ctx, pkg, identity, version, pubspec_dependencies, unnameable[0], others)

    ctx.file("BUILD.bazel", build_prelude + build_content)
    is_flutter_member = plugin_block.present or has_asset_contributions or uses_material_icons or bool(additional_licenses)
    ctx.file(MEMBER_FILE, json.encode({
        "kind": MEMBER_FLUTTER if is_flutter_member else MEMBER_DART,
        "material_icons": uses_material_icons,
        "android_lib": bool(android_src_dir or android_has_resources or android_native_build or "android" in libraries),
    }))

    # `android/BUILD.bazel` exists for a package with an Android library: the
    # member selects its `:lib` on Android, so non-Android workspaces don't
    # load it or pay the @rules_android / @rules_kotlin cost. Plugins whose
    # Gradle build compiles native Android code that autogen cannot translate
    # get a load-time fail() here instead: an Android app that links one
    # breaks loudly rather than shipping an APK missing the library.
    #
    # Gradle dependencies the reader did not check are recorded, not
    # reported here: the library is written as for the ones it read, and the
    # application that links the plugin warns, naming each line
    # (`flutter_android_plugin_libs`).
    annotated_fields = [
        field
        for field, given in [("android_deps", ctx.attr.android_deps), ("build_config_fields", ctx.attr.build_config_fields)]
        if given
    ]
    if annotated_fields and not (android_src_dir or android_has_resources):
        fail((
            "flutter_pub.annotation(package = \"{pkg}\", {field} = ...) needs a Flutter " +
            "plugin with Android sources or resources whose Android library rules_flutter " +
            "generates, and {pkg} {why}. Remove the annotation."
        ).format(
            pkg = ctx.attr.package_name,
            field = annotated_fields[0],
            why = ("has an Android library its own Gradle build makes, which rules_flutter cannot translate" if android_native_build else "is not one"),
        ))
    maven_deps = []
    maven_boms = []
    maven_unread = []
    maven_script = ""
    if android_gradle_maven and not android_native_build and "android" not in libraries:
        maven_deps = _maven_dep_dicts(android_gradle_maven)
        maven_boms = _bom_dicts(android_gradle_maven)
        maven_unread = _unread_dicts(android_gradle_maven)
        maven_script = android_gradle_maven.script

    def android_failing(message):
        # What keeps the library from being generated, and how to replace it.
        return make_android_failing_build_content(message + " " + replace_library_hint(ctx.attr.package_name, "android"))

    if "android" in libraries:
        write_android_build(ctx, build_prelude, make_android_library_alias_content(libraries["android"]))
    elif android_native_build:
        write_android_build(ctx, build_prelude, make_android_failing_build_content(android_native_build))
    elif android_unbuildable:
        write_android_build(ctx, build_prelude, android_failing(android_unbuildable))
    elif android_src_dir or android_has_resources:
        # A level the reader cannot read fails the plugin's Android build, as
        # an unbuilt native library does, rather than compiling at a guess.
        android_jvm = _read_plugin_jvm_level(ctx, pkg)
        version = pubspec.fields.get("version")
        build_config = _read_plugin_build_config_fields(ctx, pkg, str(version) if version != None else None)
        plugin_libs = _plugin_project_libraries(
            ctx,
            android_gradle_maven.projects if android_gradle_maven else [],
            pubspec_dependencies,
        )
        if android_jvm.error:
            # Its messages say how to replace the library.
            write_android_build(ctx, build_prelude, make_android_failing_build_content(android_jvm.error))
        elif plugin_libs.error:
            write_android_build(ctx, build_prelude, android_failing(plugin_libs.error))
        elif build_config.unknown:
            write_android_build(ctx, build_prelude, make_android_failing_build_content(
                unknown_build_config_message(ctx.attr.package_name, build_config.unknown),
            ))
        elif build_config.unread:
            write_android_build(ctx, build_prelude, android_failing(
                unread_build_config_message(ctx.attr.package_name, build_config.unread),
            ))
        else:
            write_android_build(ctx, build_prelude, make_android_subpackage_build_content(
                srcs = android_srcs,
                java_package = android_java_package,
                maven_deps = maven_deps,
                annotated_deps = list(ctx.attr.android_deps),
                plugin_deps = plugin_libs.labels,
                android_manifest = pkg.android_label(android_manifest) if android_manifest else "",
                consumer_proguard_specs = android_consumer_proguard_specs,
                resource_files = android_resource_files,
                jvm_level = android_jvm.level,
                build_config_fields = build_config.fields,
            ))
    _write_maven_deps(ctx, pkg, version, maven_deps, maven_unread, maven_script, list(ctx.attr.android_deps), maven_boms)
    return _repo_metadata(ctx, pkg, others)

def flutter_pub_package_impl(ctx):
    """Implementation of `flutter_pub_package`, exposed so a test can run it.

    Args:
        ctx: The repository context.

    Returns:
        The repository's `repo_metadata`.
    """
    return _flutter_pub_package_impl(ctx)

_ATTRS = {
    "package_name": attr.string(
        doc = "The pub.dev package name, or the name of the Flutter SDK package under `packages/` of the Flutter source.",
        mandatory = True,
    ),
    "version": attr.string(
        doc = "A path package's version, as pubspec.lock records it, or a Flutter SDK package's (`0.0.0`). " +
              "Unset for a hosted or git package, whose version is the one its `files` repository fetched.",
    ),
    "files": attr.label(
        doc = "The repository holding a hosted, git or Flutter SDK package's files, as rules_dart's " +
              "`pub_files_label` names it: `pub_archive_files`, `pub_git_files` or a package of `flutter_source_packages`. " +
              "What `pub_archive_files` or `pub_git_files` records it fetched is the package's version, " +
              "source. Unused with `directory` or `framework_json`.",
    ),
    "lock": attr.label(
        doc = "A `path` package's lock (`flutter_pub_path_package` only). The package is linked from the " +
              "directory `path` names from it. With `path`, it is what the package is built from, as rules_dart's " +
              "`pub` states it for the same lock entry (`pub_lock_path_source`).",
    ),
    "path": attr.string(
        doc = "A `path` package's `description.path` in `lock`: relative to the lock's directory, or absolute.",
        default = "",
    ),
    "framework_json": attr.label(
        doc = "The `flutter_framework.json` of a framework source holding this package as `packages/<package_name>`, " +
              "for a Flutter SDK package of an SDK whose framework is not the release.",
        allow_single_file = True,
    ),
    "unusable": attr.string(
        doc = "Why the package cannot be built, for a Flutter SDK package its SDK does not have: " +
              "the package's target then fails with it when something uses it.",
    ),
    "sdks": attr.string_list(
        doc = "For a Flutter SDK package, the SDKs whose framework it is from, whose " +
              "needs of the locked packages it checks; empty for any other package.",
    ),
    "prefix": attr.string(
        doc = "The prefix of the index the package is planned against: the build's, or another SDK framework's.",
        default = "flutter_pub",
    ),
    "index": attr.label(
        doc = "The index of `prefix` (`index_label`), read where the package needs the locks: " +
              "a Flutter SDK package, an overlay, an Android plugin's Gradle projects, another package's files.",
    ),
    "code_assets": attr.string_list(
        doc = "Labels of `dart_code_asset` targets standing in for this " +
              "package's build hook. Resolved by the extension from " +
              "rules_dart's curated registry, so a user depending on, say, " +
              "`drift` never names `sqlite3`. Attached to the generated " +
              "package target rather than to the application, which is what " +
              "makes them propagate the way pub's own assets do.",
        default = [],
    ),
    "android_deps": attr.string_list(
        doc = "Labels of `@rules_flutter_maven` artifacts to add to the " +
              "package's Android library, from the root's " +
              "`flutter_pub.annotation`. Written as the labels' canonical " +
              "strings, so the repository stays fetchable by the root's name for it.",
        default = [],
    ),
    "build_config_fields": attr.string_dict(
        doc = "Values of the plugin's `buildConfigField`s, by field name, from the root's " +
              "`flutter_pub.annotation`, each a Java expression. They replace what the reader reads.",
        default = {},
    ),
    "libraries": attr.string_dict(
        doc = "The libraries that replace the plugin's generated native library on a platform, " +
              "by platform (`android`, `ios`, `linux`, `macos`, `windows`), from the root's " +
              "`flutter_pub.annotation(<platform>_library = ...)`, as the labels' canonical strings.",
        default = {},
    ),
    "ignore_hook": attr.bool(
        doc = "Treat this package's build hook as irrelevant. Without it, a " +
              "package shipping a hook that nothing replaces is recorded and " +
              "the application that reaches it fails, rather than building " +
              "cleanly and dying at runtime on an unresolved native symbol.",
        default = False,
    ),
    "overlay_roots": attr.label_list(
        doc = "BUILD.bazel anchors for overlay trees. Each label points at " +
              "a `flutter/ext/BUILD.bazel` (or equivalent) that anchors a directory " +
              "tree of `<package>/<version>/BUILD.bazel.tpl` overrides. The " +
              "rule walks the roots in order and uses the first match. " +
              "User-supplied roots come before the bundled " +
              "`@rules_flutter//flutter/ext:BUILD.bazel`.",
        allow_files = True,
        default = [],
    ),
}

flutter_pub_package = repository_rule(
    implementation = _flutter_pub_package_impl,
    attrs = _ATTRS,
    doc = "A single Flutter pub package's source repository, naming its files where its files repository holds them, which emits its member: a `flutter_pub_member` (a plugin when `flutter.plugin` is present, otherwise a package bundling fonts, assets or shaders) or rules_dart's `pub_package_member` (for a package with nothing of Flutter's). When Apple sources are detected, also emits per-platform `flutter_apple_plugin_library` sub-targets. Honors per-package overlay BUILD.bazel.tpl overrides under `overlay_roots`, which replace the member with a whole target. The package's library repository (`flutter_pub_library_repo`) builds the member with the others of its dependency cycle. The `flutter pub get` analog of `pub_lock_package`.",
)

# A `path` package, built from its directory: the checkout's, or this
# machine's, outside the repository. Local, as Bazel's `local_repository` is,
# and as rules_dart's `pub_lock_path_package`: never reproducible, fetched
# again when the server restarts or a file it read changes, and left out by
# `bazel vendor`, which would fix it to one content.
flutter_pub_path_package = repository_rule(
    implementation = _flutter_pub_package_impl,
    attrs = _ATTRS,
    local = True,
    doc = "`flutter_pub_package` of a `path` package of a lock, built from the directory the lock names.",
)
