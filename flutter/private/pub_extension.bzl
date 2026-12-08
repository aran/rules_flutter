"""The implementation of the `pub` extension (`@rules_flutter//flutter/pub:extensions.bzl`).

It resolves pub dependencies (including Flutter SDK packages like package:flutter)
from `pubspec.lock` files. It is separate from the `flutter` extension so that a
lock it refuses breaks only the builds that use its repositories, never the
toolchains, and `bazel run @rules_flutter//flutter/pub`, which fixes the lock,
still runs.

The extension itself is defined in `flutter/pub/extensions.bzl`: a module
extension is identified by the file that defines it and its name.
"""

load("@rules_dart//dart/ext:registry.bzl", "curated_code_assets")
load("@rules_dart//dart/pub:pub_cycle_plan.bzl", "module_cycles", "plan_cycles")
load("@rules_dart//dart/pub:pub_lock_package.bzl", "plan_pub_locks", "pub_archive_files", "pub_files_label", "pub_git_files", "pub_lock_resolved_pubspec", "root_only_settings")
load("@rules_dart//dart/pub:pub_versions.bzl", "CHECK_LEVELS")
load("@rules_dart//dart/pub:yaml_parser.bzl", "parse_pubspec_lock")
load("//flutter/private:android_plugin_maven.bzl", "MAVEN_DEPS_FILE", "flutter_android_maven", "flutter_android_maven_requirements_repo")
load("//flutter/private:apple_app_settings_repo.bzl", "flutter_apple_app_libraries", "flutter_apple_app_settings")
load("//flutter/private:apple_plugin_repo.bzl", "apple_repo", "flutter_apple_plugin_repo")
load("//flutter/private:flutter_face_repo.bzl", "flutter_face_repo")
load("//flutter/private:flutter_framework_package.bzl", "flutter_framework_package")
load("//flutter/private:flutter_gen_l10n_repo.bzl", "flutter_gen_l10n_repo")
load("//flutter/private:flutter_pub_goldens.bzl", "flutter_pub_goldens")
load("//flutter/private:flutter_pub_index.bzl", "ANDROID_MAVEN_REPO", "APPLE_APP_SETTINGS_REPO", "DECLARE", "FROM_LOCK", "GOLDENS_REPO", "INDEX_REPO", "SPOKE_PREFIX", "android_maven_requirements_repo", "apple_app_libraries_repo", "files_repo", "flutter_pub_index", "index_label", "index_repo", "library_repo", "pubspec_repo", "repo_label", "sdk_prefix", "sdk_source_repo", "source_repo")
load("//flutter/private:flutter_pub_library_repo.bzl", "flutter_pub_library_repo")
load("//flutter/private:flutter_pub_lock_hub.bzl", "flutter_pub_lock_hub")
load("//flutter/private:flutter_pub_package.bzl", "flutter_pub_package", "flutter_pub_path_package")
load("//flutter/private:flutter_resolved_package.bzl", "flutter_resolved_package")
load("//flutter/private:flutter_sdks_repo.bzl", "SDKS_FILE", "decode_sdks")
load("//flutter/private:flutter_source_packages.bzl", "flutter_source_packages")
load("//flutter/private:flutter_unsupported_package.bzl", "flutter_unsupported_package", "ignored_package_message", "unsupported_package_message")
load("//flutter/private:framework_source.bzl", "missing_sdk_package_message")
load("//flutter/private:lock_entry_kind.bzl", "ENGINE_PROVIDED", "FLUTTER_SOURCE", "lock_entry_kind", "supplied_by_flutter")
load("//flutter/private:pub_settings.bzl", "root_annotations", "unknown_annotation")
load("//flutter/private:swift_packages.bzl", "SWIFT_PACKAGES_FILE", "SWIFT_PACKAGES_REPO", "declare_swift_packages")
load("//flutter/private:versions.bzl", "flutter_sdk_packages", "flutter_source_sha256")

visibility("//flutter/...")

# The name of the SDK every build has: the default `flutter.toolchain`.
DEFAULT_SDK_NAME = "flutter"

# What runs pub with the pinned toolchain, for the commands messages give. It
# runs while the locks are refused: it needs the toolchain, which the `flutter`
# extension makes, and no repository of the `pub` extension, nor of rules_dart's.
PUB_RUNNER = "@rules_flutter//flutter/pub"

# The SDKs the `flutter` extension declared, as `flutter_sdks_repo` writes them.
_SDKS = Label("@flutter_sdks//:" + SDKS_FILE)

def framework_json(framework):
    """The label of `flutter_framework.json` in a framework source."""
    return Label("@@{}//:flutter_framework.json".format(framework.repo_name))

pub_from_lock_tag = tag_class(attrs = {
    "name": attr.string(
        doc = """\
Repository name for the resolved packages hub: `@<name>//:<package>` for each
package of the lock. Several tags may share a name, in this or other modules;
the hub then holds the packages of all their locks, each aliased once.

Every package is one repository for the whole build, however many hubs list it,
so a name starting with `flutter_pub` is reserved. The locks that list a package
must agree on its source and, for a git package, its commit. Hosted versions
may differ: each lock's version is a minimum and the build gets the highest any
lock records, in any module (see `flutter_pub.settings`). One version has one
digest in every lock.
""",
        mandatory = True,
    ),
    "lock": attr.label(
        doc = "The pubspec.lock file to parse.",
        mandatory = True,
        allow_single_file = True,
    ),
    "resolve": attr.string_keyed_label_dict(
        doc = """\
Lock packages, each mapped to the target that builds it: a `flutter_library`,
`flutter_plugin` or `dart_library` whose `dart_package_metadata` has the pub
package's name as its `package_name` (a target that declares another name fails
analysis, naming both). Every
hub's `@<hub>//:<package>` for it is that target, and a hosted package that
depends on the package gets it too, for the whole build: another lock's entry
for the package is not fetched, and a package mapped to different targets by two
tags fails.

Every `path` package of the lock must be named in exactly one of `resolve`,
`build_from_pubspec` and `ignored`. Map a `path` package here when a target
builds it: a package of this repository with its own BUILD file, generated
code, or a package pub reads from a sibling checkout and Bazel takes from a
`bazel_dep`. Where the lock's path points is pub's concern only. Only the
package name the target declares is checked, at analysis. A hosted, git or sdk
package may be mapped, to replace it for the whole graph with a fork or a
patched copy, from any repository; the locked package is then not fetched, and
its version is not checked. Naming a package the lock does not list is an
error.

```starlark
flutter_pub.from_lock(
    name = "deps",
    lock = "//apps/greeter:pubspec.lock",
    resolve = {
        "greeting": "//packages/greeting",
        "tagline": "//packages/tagline:tagline_lib",
        "intl": "//third_party/intl",  # replaces the locked hosted package
    },
)
```
""",
        default = {},
    ),
    "build_from_pubspec": attr.string_list(
        doc = """\
`path` packages of the lock that have no Bazel build, to build from their
directory exactly as a package from pub.dev or git is built: its Dart library,
its fonts, assets and shaders, and its plugin code for Android (Kotlin and Java
from `android/src/main`, with the namespace, manifest, resources, Maven
dependencies and ProGuard files its Gradle build declares), iOS, macOS, Linux
and Windows. This is what `flutter build` does with every `path` package. The
package's facts are read from its pubspec and Gradle files, not restated in
Bazel.

The directory is the lock's `path`, relative to the lock's directory, as pub
reads it. It may be outside this repository, by an absolute path or one
leaving it; the build then depends on this machine, and a lock with an
absolute path works only where it was written. The package's repository is
local wherever the directory is, so `bazel vendor` leaves it out and it is
fetched again when Bazel's server restarts. Bazel links its `pubspec.yaml`,
`lib/`, `hook/`, license files, platform directories and the directories its
pubspec lists assets, fonts and shaders from, and fetches the package again when
any of them changes; tool output such as `build/`, `.dart_tool/` and
`android/.gradle/` is not read. A directory that holds a Bazel build (a `BUILD`,
`BUILD.bazel`, `MODULE.bazel`, `REPO.bazel` or `WORKSPACE` file) is refused: map
it with `resolve` instead. A directory whose code is generated, or built by
Bazel another way (a Rust library behind an FFI plugin, say), needs `resolve`
too: its pubspec does not say how to build it.

```starlark
flutter_pub.from_lock(
    name = "deps",
    lock = "//:pubspec.lock",
    build_from_pubspec = ["keyboard_android"],
)
```

Naming a package the lock does not list, or lists from another source, is an
error. Two locks that build one package from different directories fail.
""",
        default = [],
    ),
    "ignored": attr.string_dict(
        doc = """\
`path` packages of the lock that no Bazel build may contain, each with the
reason: a package only a tool run outside Bazel uses, say. The hub still has a
label for the package, so the lock loads; any target that depends on it fails
at analysis with ``package `<package>` (in <lock>) is ignored: <reason>``. Nothing that does
not depend on it is affected.

```starlark
flutter_pub.from_lock(
    name = "deps",
    lock = "//:pubspec.lock",
    ignored = {"release_tool": "run with `dart run` outside Bazel"},
)
```

Naming a package the lock does not list, or lists from another source, is an
error.
""",
        default = {},
    ),
    "swift_package_resolved": attr.label(
        doc = """\
The root module's `Package.resolved`: the one its rules_swift_package_manager
`swift_deps.from_package(resolved = ...)` reads, which pins the Swift packages
this lock's Apple plugins depend on (`.package(url:)` in a plugin's
`Package.swift`, as the Firebase plugins' `firebase-ios-sdk`). The root
declares those packages and hands each to this extension with `inject_repo`;
rules_flutter reads the file to check that each pin meets what the plugins'
manifests require. `bazel run @<name>//swift:packages` prints the lines the
root needs. The files of all tags must agree on each package.
""",
        allow_single_file = True,
    ),
    "ignore_hooks": attr.string_list(
        doc = "Pub package names whose `hook/build.dart` is knowingly " +
              "irrelevant to this build (its native code is never reached). " +
              "Suppresses the unreplaced-hook error for them, for the whole " +
              "build: the names of every tag are one set. This is a " +
              "declaration you make deliberately; it is never a default. Only " +
              "the root module may set it: whether a hook matters depends on " +
              "the programs the build makes, which are the root's.",
        default = [],
    ),
})

pub_settings_tag = tag_class(
    attrs = {
        "check_direct_dependencies": attr.string(
            doc = "What to do when one of the root module's own requests (a hosted " +
                  "entry of a lock the root passes to `flutter_pub.from_lock`) is raised " +
                  "by a higher request elsewhere in the build: `warning` (the default) " +
                  "prints the package, both versions, who raised it and the command that " +
                  "raises the root's lock, `error` fails the build with that message, and " +
                  "`off` says nothing. Raising another module's request is what a minimum " +
                  "means and is never reported. Bazel's `--check_direct_dependencies` does " +
                  "the same for `bazel_dep`.",
            default = "warning",
            values = CHECK_LEVELS,
        ),
    },
    doc = "How the extension reports the build's version choices. Every hosted entry " +
          "of every `flutter_pub.from_lock` lock, in any module, is a request for at " +
          "least that version, and the highest is built, as Bazel's minimal version " +
          "selection does for modules. Two requests of one version must pin one digest, " +
          "and all of a package's requests one registry. Only the root module may use " +
          "this tag, at most once.",
)

pub_annotation_tag = tag_class(
    attrs = {
        "package": attr.string(
            doc = "The pub package to annotate. A package one of the build's " +
                  "`flutter_pub.from_lock` locks lists, and built by rules_flutter.",
            mandatory = True,
        ),
        "android_deps": attr.label_list(
            doc = "Artifacts of `@rules_flutter_maven` to add to the package's " +
                  "generated Android library, for a plugin whose Gradle build " +
                  "declares dependencies rules_flutter does not read (`files(...)`, " +
                  "a version catalog). Each is linked, checked against " +
                  "what `@rules_flutter_maven` resolves, and listed by the app's " +
                  "`<app>_maven_artifacts` as the plugin's own Gradle ones are. The " +
                  "package must be a plugin with Android sources that rules_flutter " +
                  "generates the library of: not one with a `plugin_overlays` " +
                  "`android/BUILD.bazel.tpl`, which lists its own dependencies.",
            default = [],
        ),
        "build_config_fields": attr.string_dict(
            doc = "Values of the `buildConfigField`s the package's Gradle build " +
                  "declares, by field name, each the Java expression Gradle's third " +
                  "argument gives: a string keeps its quotes, so a version is " +
                  "`\"\\\"1.2.3\\\"\"` in MODULE.bazel. " +
                  "They replace what rules_flutter reads or recognises, for a field " +
                  "whose value it cannot compute without running Gradle; the type " +
                  "stays the one the Gradle line declares. A field the Gradle build " +
                  "does not declare fails the plugin's Android build, naming it. An " +
                  "annotation names a package, not a version: a value that is a " +
                  "version goes stale when the lock moves the package.",
            default = {},
        ),
        "android_library": attr.label(
            doc = "A library to build the plugin's Android native code from, in place of the one " +
                  "rules_flutter generates from its sources, or the stand-in that fails its Android " +
                  "build when it cannot: a `flutter_android_plugin_library`, or any Android library, visible to the package's repository " +
                  "(`//visibility:public`). Only that platform's library is replaced; the " +
                  "plugin's registration still comes from its pubspec, and its other platforms " +
                  "stay generated. The pubspec must list the platform under " +
                  "`flutter.plugin.platforms`, and the package must not have a plugin overlay. " +
                  "An Android build links it as the plugin's Android library, and " +
                  "`flutter_android_aar` publishes it under the plugin's Gradle `group`. It " +
                  "brings its own dependencies: the plugin's Gradle dependencies are not " +
                  "required of `@rules_flutter_maven` for it, and `android_deps` and " +
                  "`build_config_fields`, which add to the generated library, cannot go with it.",
        ),
        "ios_library": attr.label(
            doc = "A library to build the plugin's iOS native code from, in place of the one " +
                  "rules_flutter generates from its sources, or the stand-in that fails its iOS " +
                  "build when it cannot: a `flutter_apple_plugin_library` of `platform = \"ios\"` or `\"darwin\"`, visible to the package's repository " +
                  "(`//visibility:public`). Only that platform's library is replaced; the " +
                  "plugin's registration still comes from its pubspec, and its other platforms " +
                  "stay generated. The pubspec must list the platform under " +
                  "`flutter.plugin.platforms`, and the package must not have a plugin overlay. " +
                  "Its module must be named after the package, which the plugin registrant imports.",
        ),
        "linux_library": attr.label(
            doc = "A library to build the plugin's Linux native code from, in place of the one " +
                  "rules_flutter generates from its sources, or the stand-in that fails its Linux " +
                  "build when it cannot: a `flutter_linux_plugin_library`, visible to the package's repository " +
                  "(`//visibility:public`). Only that platform's library is replaced; the " +
                  "plugin's registration still comes from its pubspec, and its other platforms " +
                  "stay generated. The pubspec must list the platform under " +
                  "`flutter.plugin.platforms`, and the package must not have a plugin overlay.",
        ),
        "macos_library": attr.label(
            doc = "A library to build the plugin's macOS native code from, in place of the one " +
                  "rules_flutter generates from its sources, or the stand-in that fails its macOS " +
                  "build when it cannot: a `flutter_apple_plugin_library` of `platform = \"macos\"` or `\"darwin\"`, visible to the package's repository " +
                  "(`//visibility:public`). Only that platform's library is replaced; the " +
                  "plugin's registration still comes from its pubspec, and its other platforms " +
                  "stay generated. The pubspec must list the platform under " +
                  "`flutter.plugin.platforms`, and the package must not have a plugin overlay. " +
                  "Its module must be named after the package, which the plugin registrant imports.",
        ),
        "windows_library": attr.label(
            doc = "A library to build the plugin's Windows native code from, in place of the one " +
                  "rules_flutter generates from its sources, or the stand-in that fails its Windows " +
                  "build when it cannot: a `flutter_windows_plugin_library`, visible to the package's repository " +
                  "(`//visibility:public`). Only that platform's library is replaced; the " +
                  "plugin's registration still comes from its pubspec, and its other platforms " +
                  "stay generated. The pubspec must list the platform under " +
                  "`flutter.plugin.platforms`, and the package must not have a plugin overlay.",
        ),
    },
    doc = "Adds to one pub package's generated targets what its own files cannot " +
          "say, as `crate.annotation` does for a Rust crate. Only the root module " +
          "may use this tag, once per package. A package no lock lists, or one " +
          "the field cannot apply to, fails the build, naming it.",
)

pub_cycle_tag = tag_class(
    attrs = {
        "packages": attr.string_list(
            doc = "Every package of the cycle. Each must be one a " +
                  "`flutter_pub.from_lock()` lock lists and the build builds, " +
                  "and none may be in another `flutter_pub.cycle()` of the module.",
            mandatory = True,
        ),
    },
    doc = "Pub packages that depend on each other in a cycle, built as one library. " +
          "Pub allows a cycle and Bazel does not, so a cycle builds only where it is " +
          "declared; an undeclared one fails when it is planned, giving the declaration " +
          "to write. Like versions, cycles are build-wide, and the root module decides: " +
          "its declarations must each be exactly a cycle at the versions the build " +
          "fetches, or the build fails (so a declaration cannot outlive its cycle). " +
          "Another module's declarations, and rules_dart's curated ones " +
          "(`curated_cycles()` in `@rules_dart//dart/ext:registry.bzl`, such as " +
          "`dio` and `dio_web_adapter`), apply where they are exactly a cycle and are " +
          "inert where they are not.",
)

pub_plugin_overlays_tag = tag_class(attrs = {
    "roots": attr.label_list(
        doc = "BUILD.bazel anchors for user-supplied overlay trees. Each " +
              "label points at a `flutter/ext/BUILD.bazel` (or equivalent) that " +
              "anchors a directory tree of `<package>/<version>/BUILD.bazel.tpl` " +
              "overrides. flutter_pub_package walks user roots first, then the " +
              "bundled `@rules_flutter//flutter/ext:BUILD.bazel`. A template declares " +
              "its language version and its dependencies by placeholder " +
              "(`{LANGUAGE_VERSION}`, `{DEPS}`), never by hand; see " +
              "docs/TESTING.md \"Native Assets overlay authoring\".",
        allow_files = True,
        default = [],
    ),
})

def _framework_variants(sdks):
    """The prefix of the repositories that hold each SDK's framework packages, by SDK name.

    There is one repository per package for the whole build, so the default
    SDK's framework packages are the build's own (`SPOKE_PREFIX`). Another SDK
    shares them when it has the same framework (the same release, or the same
    framework source); otherwise its framework's packages are repositories of
    their own, one per package, named by `sdk_prefix` of the first SDK to have
    that framework and shared by every SDK that has it.
    """
    key_prefix = {_framework_key(sdks[DEFAULT_SDK_NAME]): SPOKE_PREFIX}
    prefixes = {DEFAULT_SDK_NAME: SPOKE_PREFIX}
    for name in sorted(sdks.keys()):
        key = _framework_key(sdks[name])
        if key not in key_prefix:
            key_prefix[key] = sdk_prefix(name)
        prefixes[name] = key_prefix[key]
    return prefixes

def _source_package(sources, version, package):
    """The label of a release's package among its `flutter_source_packages`, declaring them on first use.

    Args:
        sources: The versions declared so far, which this adds to.
        version: The Flutter release.
        package: A package of the release (`flutter_sdk_packages`).

    Returns:
        The label of the package's pub files root, for a source repository's
        `files` or `source`.
    """
    if version not in sources:
        flutter_source_packages(
            name = sdk_source_repo(version),
            flutter_version = version,
            sha256 = flutter_source_sha256(version),
            packages = flutter_sdk_packages(version),
        )
        sources[version] = sdk_source_repo(version)
    return pub_files_label(sources[version], "packages/" + package)

def _framework_representatives(sdks, prefixes):
    """For each prefix that holds framework packages, the SDKs whose they are: the release first, then by name.

    The first is the one the packages are built from; messages name them all.
    """
    reps = {}
    for name in sorted(sdks.keys(), key = lambda n: (n != DEFAULT_SDK_NAME, n)):
        reps.setdefault(prefixes[name], []).append(sdks[name])
    return reps

def _framework_key(sdk):
    """What two SDKs must share for them to share their framework's packages."""
    if sdk.framework:
        return "source " + str(sdk.framework)
    return "release " + sdk.version

def pub_extension(module_ctx):
    """The implementation of the `pub` extension: a repository per lock package.

    Args:
        module_ctx: The module extension context.

    Returns:
        The extension metadata.
    """

    # The SDKs, as the `flutter` extension declared them. Read from its
    # repository so that extension never reads a lock: a problem with the
    # locks fails this extension's repositories alone, and the toolchains,
    # with the `@rules_flutter//flutter/pub` runner that fixes the locks, still
    # work.
    sdks = decode_sdks(module_ctx.read(_SDKS))

    # The gen-l10n generator of each SDK, carved out of its flutter_tools, and
    # the fixed name that follows the selected SDK. Here, not in `flutter`,
    # because its dependencies are packages of the locks (rules_flutter's own
    # lock among them). Declared unconditionally because bzlmod repositories
    # are lazy: a workspace that never references them never fetches the
    # tarball. The index exists only when a module has a lock, and a label
    # naming a repository the extension does not make fails the extension.
    has_locks = bool([t for mod in module_ctx.modules for t in mod.tags.from_lock])
    for name in sorted(sdks.keys()):
        sdk = sdks[name]
        released = sdk.version and not sdk.framework
        flutter_gen_l10n_repo(
            name = name + "_gen_l10n_src",
            flutter_version = sdk.version or "",
            framework_json = framework_json(sdk.framework) if sdk.framework else None,
            sha256 = flutter_source_sha256(sdk.version) if released else "",
            index = index_label() if has_locks else None,
        )
    flutter_face_repo(
        name = "flutter_gen_l10n",
        sdks = {name: "@{}_gen_l10n_src".format(name) for name in sdks},
        targets = {"gen_l10n": "{prefix}//:gen_l10n"},
    )

    # Collect user-supplied overlay roots from
    # `flutter_pub.plugin_overlays(...)` tags. They're applied to every
    # flutter_pub_package invocation in the order seen, then the bundled
    # `@rules_flutter//flutter/ext` root. This makes any pub plugin user-fixable locally
    # — drop a `<workspace>/plugin_overlays/<pkg>/<major>/BUILD.bazel.tpl` and
    # register the root in MODULE.bazel; the next build picks it up.
    user_overlay_roots = []
    for mod in module_ctx.modules:
        for tag in mod.tags.plugin_overlays:
            user_overlay_roots.extend(tag.roots)

    # Handle flutter_pub.from_lock() tags: resolve pubspec.lock with Flutter
    # SDK support. Every tag of every module is read first, because a package
    # is one repository for the whole build: rules_dart's `plan_pub_locks`
    # decides, over every lock, which entry each package is built from, as
    # rules_dart's `pub` decides it.
    # How a raised root lock is reported, and which hooks do not matter, are
    # the root's to say: another module's statement of either fails.
    settings = root_only_settings(module_ctx.modules, extension = "flutter_pub")
    if settings.error:
        fail(settings.error)

    # What a package is built with beyond its own files is the root's too.
    annotations = root_annotations(
        module_ctx.modules,
        # `@rules_flutter_maven` is only read when an annotation needs it: a
        # build that annotates nothing need not have it.
        str(Label("@rules_flutter_maven//:_"))[:-1] if [m for m in module_ctx.modules if m.tags.annotation] else "",
    )
    if annotations.error:
        fail(annotations.error)

    tags = []
    for mod in module_ctx.modules:
        for pub_tag in mod.tags.from_lock:
            lock = parse_pubspec_lock(module_ctx.read(pub_tag.lock), str(pub_tag.lock))

            # The lock is checked against each SDK's framework by that SDK's own
            # `package:flutter` spoke, which only the SDK a build selects
            # fetches.
            tags.append(struct(module = mod, tag = pub_tag, packages = lock.packages, flutter_constraint = lock.sdks.get("flutter", "")))

    cycles = [module_cycles(mod) for mod in module_ctx.modules]
    if not tags and annotations.by_package:
        fail(unknown_annotation(annotations.by_package, []))
    if not tags:
        # Nothing is built, so a root declaration names no package of a cycle.
        planned = plan_cycles(cycles, built = {}, declare = DECLARE, from_lock = FROM_LOCK)
        if planned.error:
            fail(planned.error)
    else:
        _declare_pub_packages(module_ctx, tags, settings, annotations.by_package, sdks, user_overlay_roots, cycles)
        declare_swift_packages(module_ctx, [t.tag.swift_package_resolved for t in tags if t.tag.swift_package_resolved])

    return module_ctx.extension_metadata(reproducible = True)

def _hub_listing(hub_packages, package):
    """A hub that lists a package: its alias follows the selected SDK."""
    return [h for h in sorted(hub_packages.keys()) if package in hub_packages[h]][0]

def _declare_pub_packages(module_ctx, tags, settings, annotations, sdks, user_overlay_roots, cycles):
    """Declares the repositories of every `flutter_pub.from_lock()` tag: one per package.

    Args:
        module_ctx: The module extension context, which finds where a `path`
            package's directory is.
        tags: One `struct(module, tag, packages, flutter_constraint)` per tag,
            `packages` being its parsed lock.
        settings: The root's `root_only_settings`: the level for its raised
            requests, and the packages whose hooks it declared irrelevant.
        sdks: The declared SDKs, by name. The default SDK's framework builds the
            build's Flutter SDK packages; another SDK with another framework
            has packages of its own.
        annotations: The root's `flutter_pub.annotation` fields, by package (`root_annotations`).
        user_overlay_roots: The overlay roots every package is built with.
        cycles: Every module's `flutter_pub.cycle()` declarations (`module_cycles`).
    """
    ignore_hooks = settings.ignore_hooks

    # Which entry of each package is built, which target serves it, or why
    # nothing can, as rules_dart's `pub` decides it. The Flutter SDK's
    # packages are rules_flutter's own (`supplied_by_flutter`): another lock's entry of
    # one is not fetched.
    plan = plan_pub_locks(
        [struct(module = t.module, tag = t.tag, packages = t.packages) for t in tags],
        SPOKE_PREFIX,
        supplied = supplied_by_flutter,
        check = settings.check,
        extension = "flutter_pub",
        runner = PUB_RUNNER,
        ctx = module_ctx,
    )
    for warning in plan.warnings:
        # Bazel warns the same way when a module raises a `bazel_dep` of the
        # root (`--check_direct_dependencies`).
        # buildifier: disable=print
        print(warning)
    if plan.errors:
        fail("\n\n".join(plan.errors))

    # The engine supplies `sky_engine`'s `dart:ui`: it needs no repository,
    # and no hub lists it.
    supplied = {
        name: s
        for name, s in plan.supplied.items()
        if lock_entry_kind(name, s.source) != ENGINE_PROVIDED
    }
    sdk_packages = sorted(supplied.keys())
    from_source = {name: s for name, s in supplied.items() if lock_entry_kind(name, s.source) == FLUTTER_SOURCE}

    # A package a lock takes from a source rules_flutter does not build still
    # has a label in each hub whose lock lists it, so the lock loads; its
    # target fails when something depends on it.
    hub_of_lock = {}

    # The pins each hub's `swift:packages` checks the plugins against.
    hub_resolved = {}
    for t in tags:
        hub_of_lock.setdefault(str(t.tag.lock), []).append(t.tag.name)
        if t.tag.swift_package_resolved:
            hub_resolved.setdefault(t.tag.name, t.tag.swift_package_resolved)
    hub_packages = {}
    for hub_name, names in plan.hubs.items():
        hub_packages[hub_name] = {name: True for name in names if name not in plan.supplied or name in supplied}
    for name, u in plan.unsupplied.items():
        for lock in u.locks:
            for hub_name in hub_of_lock.get(lock, []):
                hub_packages.setdefault(hub_name, {})[name] = True

    # The packages with a library repository: every fetched one, and every
    # Flutter SDK package but `package:flutter`, built from the Flutter source.
    built = dict(plan.fetched)
    built.update({name: s.version for name, s in from_source.items()})
    other = sorted([
        name
        for name in plan.resolved.keys() + plan.ignored.keys() + plan.unsupplied.keys() + supplied.keys()
        if name not in built
    ])

    unknown = unknown_annotation(annotations, built.keys() + other)
    if unknown:
        fail(unknown)

    # What each SDK's packages need of the locked packages is checked when
    # its spokes are fetched, which only a build that uses that SDK does: this
    # extension cannot know which SDK that is, since a flag can override the
    # root module's `flutter.use_sdk`.

    not_built = {name: why for name, why in plan.not_built.items() if name not in built}
    if "flutter" in supplied:
        not_built["flutter"] = "is `package:flutter`, which depends on no pub package"
    for name in sorted(annotations.keys()):
        if name in not_built:
            fail((
                "`flutter_pub.annotation(package = \"%s\")` names a package that %s, " +
                "so it has no Android library to add dependencies to."
            ) % (name, not_built[name]))
    planned = plan_cycles(cycles, built, not_built, declare = DECLARE, from_lock = FROM_LOCK)
    if planned.error:
        fail(planned.error)

    # The locks that list each fetched package at the version it is built at.
    version_locks = {name: pkg.locks for name, pkg in plan.hosted.items()}
    version_locks.update({name: pkg.locks for name, pkg in plan.git.items()})
    version_locks.update({name: pkg.locks for name, pkg in plan.built.items()})

    # What every repository plans against, stated once rather than on each of
    # them: the lock records each repository's attributes, so the package list
    # on every repository would grow it by the square of the package count.
    #
    # The SDKs whose frameworks differ have Flutter SDK packages of their own
    # (a framework's packages are one repository each, shared by every SDK with
    # that framework): an index per prefix, over the same locks. Which package a
    # build uses is chosen by the hubs' aliases, on the SDK the build uses.
    prefixes = _framework_variants(sdks)
    multi = len({p: True for p in prefixes.values()}) > 1

    # The `resolve`-mapped `path` packages, whose pubspec is read where the
    # first lock listing the package says it is (`plan.served`): a cycle
    # between one and the pub packages it depends on is then found when the
    # packages are planned, naming the target, not left to Bazel's own cycle
    # error.
    index_attrs = dict(
        served = {name: str(pkg.target) for name, pkg in plan.served.items()},
        pubspecs = {name: repo_label(pubspec_repo(name)) for name in plan.served},
        built = sorted(built.keys()),
        other = other,
        sdk_packages = sdk_packages,
        versions = {n: v for n, v in plan.fetched.items() if v},
        version_locks = {n: version_locks[n] for n, v in plan.fetched.items() if v},
        locks = sorted({str(t.tag.lock): True for t in tags}.keys()),
        flutter_constraints = {str(t.tag.lock): t.flutter_constraint for t in tags if t.flutter_constraint},
        cycles = [" ".join(c) for c in planned.declared],
        advisory_cycles = [" ".join(c) for c in planned.advisory],
    )

    def sources(prefix):
        # The source repository of each package of the locks, as the index of
        # `prefix` reads it: its SDK packages are those of its own framework.
        return {
            n: repo_label(source_repo(n, prefix if n in sdk_packages else SPOKE_PREFIX))
            for n in sorted(built.keys()) + other
        }

    # One SDK of each framework, by the prefix of its repositories.
    reps = _framework_representatives(sdks, prefixes)

    # The releases whose source packages are declared, by version.
    source_packages = {}

    def sdk_package_files(name, prefix):
        # The files root of a Flutter SDK package of the framework of
        # `prefix`: `packages/<name>` of its release's source, or None for
        # a framework source, whose package is its directory there, or for
        # a release without the package.
        sdk = reps[prefix][0]
        if not sdk.version or sdk.framework or name not in flutter_sdk_packages(sdk.version):
            return None
        return _source_package(source_packages, sdk.version, name)

    def roots(prefix):
        # Where each built package's root is, as the index of `prefix` reads
        # it: its files repository's root, or for a `path` package or one of
        # a framework source, its source repository, which links the
        # package's directory.
        out = {name: pub_files_label(files_repo(name)) for name in sorted(plan.hosted.keys()) + sorted(plan.git.keys())}
        out.update({name: repo_label(source_repo(name)) for name in plan.built})
        for name in from_source:
            out[name] = sdk_package_files(name, prefix) or repo_label(source_repo(name, prefix))
        return out

    flutter_pub_index(
        name = INDEX_REPO,
        via_hub = multi,
        sdk_hubs = {n: _hub_listing(hub_packages, n) for n in sdk_packages},
        sources = sources(SPOKE_PREFIX),
        roots = roots(SPOKE_PREFIX),
        **index_attrs
    )
    for prefix in sorted({p: True for p in prefixes.values() if p != SPOKE_PREFIX}.keys()):
        flutter_pub_index(
            name = index_repo(prefix),
            main_prefix = SPOKE_PREFIX,
            sdk_prefix = prefix,
            via_hub = False,
            sources = sources(prefix),
            roots = roots(prefix),
            **index_attrs
        )

    for name, target in plan.resolved.items():
        # A mapped package is one repository, the workspace target the user
        # mapped it to, so it sits among the index's `other` packages whatever
        # the locks list it from: a hosted package that depends on it reaches
        # the target, every hub's label for it is the same repository, and the
        # locked package is not fetched.
        flutter_resolved_package(
            name = source_repo(name),
            package_name = name,
            actual = str(target.target),
            lock = target.lock_label,
        )
    for name, pkg in plan.served.items():
        pub_lock_resolved_pubspec(
            name = pubspec_repo(name),
            package_name = name,
            version = pkg.version,
            lock = pkg.lock,
            path = pkg.path,
            from_lock = "flutter_pub.from_lock",
        )

    overlay_roots = user_overlay_roots + ["@rules_flutter//flutter/ext:BUILD.bazel"]

    # Create a source repo and a library repo for each built package. They are
    # all routed through flutter_pub_package — the `flutter pub get` analog —
    # so plugins surface their `flutter.plugin.platforms` metadata via
    # FlutterInfo. Pure-Dart packages are still rules_dart's own member kind;
    # the rule branches internally on whether the pubspec declares anything of
    # Flutter's. The library repo is the package's dependency cycle (usually
    # just itself) as one target: pub allows packages to depend on each other,
    # Bazel does not. Non-Flutter modules using `pub.pub()` keep using
    # rules_dart's `pub_lock_package` directly.
    #
    # Each Flutter SDK package other than `package:flutter` is built from
    # `packages/<name>` of the one pinned Flutter source exactly as a hosted
    # package is built from its archive, `flutter/ext/` overlays (keyed
    # `<package>/0.0.0`) and library repository included. `package:flutter` has
    # a rule of its own (its shaders are declared in no pubspec).

    # The packages with an Apple repository: a Flutter SDK package has one per
    # framework.
    apple_packages = {}

    swift_packages = "@{}//:{}".format(SWIFT_PACKAGES_REPO, SWIFT_PACKAGES_FILE)
    for name, u in sorted(plan.unsupplied.items()):
        flutter_unsupported_package(
            name = source_repo(name),
            package_name = name,
            message = unsupported_package_message(
                lock = ", ".join(u.locks),
                package = name,
                source = u.source,
            ),
        )
    for name, pkg in sorted(plan.ignored.items()):
        flutter_unsupported_package(
            name = source_repo(name),
            package_name = name,
            message = ignored_package_message(name, pkg),
        )
    if "flutter" in supplied:
        for prefix, sharers in reps.items():
            sdk = sharers[0]
            flutter_framework_package(
                name = source_repo("flutter", prefix),
                flutter_version = sdk.version or "",
                framework_json = framework_json(sdk.framework) if sdk.framework else None,
                source = _source_package(source_packages, sdk.version, "flutter") if sdk.version and not sdk.framework else None,
                sdks = [s.name for s in sharers],
                prefix = prefix,
                index = index_label(prefix),
            )

    def spoke(name, version, prefix = SPOKE_PREFIX, files = None):
        # Every built package's library repository and Apple repository.
        flutter_pub_library_repo(name = library_repo(name, prefix), package_name = name, prefix = prefix, index = index_label(prefix))
        flutter_apple_plugin_repo(
            name = apple_repo(name, prefix),
            package_name = name,
            version = version,
            source = repo_label(source_repo(name, prefix)),
            files = files,
            swift_packages = swift_packages,
        )
        apple_packages[name] = True

    def member(name, version):
        # What a fetched package's source repository is built with.
        return dict(
            name = source_repo(name),
            package_name = name,
            overlay_roots = overlay_roots,
            # rules_dart's curated registry is the single source of truth
            # for which pub package a Bazel-built native library stands in
            # for, and at which versions. Consulting it here is what makes a
            # Flutter app depending on, say, `drift` get `sqlite3`'s
            # library without naming it: the asset lands on the package
            # that owns it, so it propagates through the Dart graph exactly
            # as pub's own would.
            code_assets = curated_code_assets(name, version),
            ignore_hook = name in ignore_hooks,
            index = index_label(),
            android_deps = annotations.get(name, {}).get("android_deps", []),
            build_config_fields = annotations.get(name, {}).get("build_config_fields", {}),
            libraries = annotations.get(name, {}).get("libraries", {}),
        )

    for name, pkg in sorted(plan.hosted.items()):
        spoke(name, pkg.version, files = pub_files_label(files_repo(name)))
        pub_archive_files(
            name = files_repo(name),
            package_name = name,
            version = pkg.version,
            sha256 = pkg.sha256,
            base_url = pkg.url,
        )
        flutter_pub_package(
            files = pub_files_label(files_repo(name)),
            **member(name, pkg.version)
        )
    for name, pkg in sorted(plan.git.items()):
        # A repository package is fetched at the commit the lock records, laid
        # out as pub lays it out, and built as a hosted package is. A relative
        # url is resolved against the lock's directory; any other leaves the
        # lock out, so editing the lock does not refetch the package.
        e = pkg.entry
        spoke(name, e.version, files = pub_files_label(files_repo(name)))
        pub_git_files(
            name = files_repo(name),
            package_name = name,
            version = e.version,
            url = e.url,
            resolved_ref = e.resolved_ref,
            path = e.path,
            lock = e.lock,
        )
        flutter_pub_package(
            files = pub_files_label(files_repo(name)),
            **member(name, e.version)
        )
    for name, pkg in sorted(plan.built.items()):
        # The directory pub reads, built from its pubspec as a hosted
        # package is built from its archive, by a local repository,
        # wherever the directory is.
        e = pkg.entry
        spoke(name, e.version)
        flutter_pub_path_package(
            version = e.version,
            lock = e.lock_file,
            path = e.path,
            **member(name, e.version)
        )
    for name, s in sorted(from_source.items()):
        for prefix, sharers in reps.items():
            sdk = sharers[0]
            files = sdk_package_files(name, prefix)
            spoke(name, s.version, prefix, files)
            unusable = ""
            if sdk.version and not sdk.framework and not files:
                # Only a build of this SDK fails: another SDK may have the
                # package.
                unusable = missing_sdk_package_message(name, sdk.version)
            flutter_pub_package(
                name = source_repo(name, prefix),
                files = files,
                unusable = unusable,
                package_name = name,
                version = s.version,
                framework_json = framework_json(sdk.framework) if sdk.framework else None,
                sdks = [x.name for x in sharers],
                prefix = prefix,
                index = index_label(prefix),
                overlay_roots = overlay_roots,
                android_deps = annotations.get(name, {}).get("android_deps", []),
                build_config_fields = annotations.get(name, {}).get("build_config_fields", {}),
                libraries = annotations.get(name, {}).get("libraries", {}),
            )

    # The build's Android Maven data: what every built spoke's Gradle build
    # declares, against what `@rules_flutter_maven` resolved. An Android app's
    # `flutter_android_plugin_libs` checks the part its plugins need, and a
    # spoke's `android/` package reads what resolved, so only Android builds
    # fetch it. The Flutter SDK packages are those of the selected SDK's
    # framework, so there is a set of requirements per framework, and a build
    # reads only its own.
    #
    # Likewise the build's Apple plugins whose Package.swift decides its
    # defines from the app, which an Apple app builds for itself.
    for prefix in reps:
        flutter_android_maven_requirements_repo(
            name = android_maven_requirements_repo(prefix),
            spokes = [
                "@{}//:{}".format(source_repo(name, prefix if name in sdk_packages else SPOKE_PREFIX), MAVEN_DEPS_FILE)
                for name in sorted(built.keys())
            ],
        )
        owners = {name: prefix if name in sdk_packages else SPOKE_PREFIX for name in apple_packages}
        flutter_apple_app_libraries(
            name = apple_app_libraries_repo(prefix),
            packages = owners,
            sources = {name: repo_label(source_repo(name, owner)) for name, owner in owners.items()},
        )
    flutter_android_maven(
        name = ANDROID_MAVEN_REPO,
        sdks = {sdk: android_maven_requirements_repo(prefix) for sdk, prefix in prefixes.items()},
    )

    # Whether any library reads the app is one value for every SDK (a
    # transition reads it). Under one framework it is exact; under several,
    # the Flutter SDK packages with Apple code are taken to, rather than read
    # every framework's.
    flutter_apple_app_settings(
        name = APPLE_APP_SETTINGS_REPO,
        sdks = {sdk: apple_app_libraries_repo(prefix) for sdk, prefix in prefixes.items()},
        packages = {name: SPOKE_PREFIX for name in apple_packages if not multi or name not in sdk_packages},
        sources = {name: repo_label(source_repo(name)) for name in apple_packages if not multi or name not in sdk_packages},
        assume_any = multi and bool([name for name in apple_packages if name in sdk_packages]),
    )

    if "flutter_test" in built:
        flutter_pub_goldens(name = GOLDENS_REPO)

    # One hub repo per name, with aliases for the packages of its lock(s). Two
    # tags of one name are one hub holding both locks' packages.
    # flutter_pub.from_lock() always uses `flutter_pub_lock_hub` (not
    # rules_dart's plain `pub_lock_hub`) for its `android/` and `goldens/`
    # packages. Non-Flutter pub.pub() consumers keep using rules_dart's plain
    # hub.
    for hub_name, packages in sorted(hub_packages.items()):
        flutter_pub_lock_hub(
            name = hub_name,
            hub_name = hub_name,
            packages = sorted(packages.keys()),
            built_packages = sorted([n for n in packages if n in built]),
            sdk_packages = [n for n in sdk_packages if n in packages],
            sdk_prefixes = prefixes,
            apple_packages = [n for n in sorted(packages.keys()) if n in apple_packages],
            swift_package_resolved = hub_resolved.get(hub_name),
        )
