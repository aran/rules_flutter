"""Repository rule vendoring the `flutter gen-l10n` generator from flutter_tools.

`flutter gen-l10n` is not a build_runner Builder and not a shipped binary — it
is a command inside `flutter_tools`, which the rules deliberately do not
download (they take engine artifacts plus framework source, never the CLI). Its
generator code is nevertheless ordinary Dart, sitting in the same GitHub tarball
`flutter_framework_package` already fetches for `package:flutter`.

Importing it as-is is not viable: Dart resolves dependencies by *file import*,
not by call graph, so `gen_l10n.dart` transitively reaches 187 files and 33 pub
packages — the whole tool, including Xcode, CocoaPods, Gradle and device
discovery. Six import edges carry all of that, and every one of them exists for
command-line plumbing the generator itself never needs: an argument parser bound
to `FlutterCommand`, a `dart format` invocation reached through `Artifacts`, an
analytics-consent prompt, and a one-line default that reads `globals`.

Cutting those six drops the closure to the 20 files listed in `_SUBSET_SRCS`
and 7 mundane pub packages. A seventh patch removes the `NetworkInterface`
wrapper from `base/io.dart`: gen-l10n does no networking, so it is dead weight
in the subset for the same reason the analytics prompt is.

**That seventh cut is not a version workaround and must not be reverted.** It
happens also to remove the subset's only use of a `dart:io` API newer than
flutter_tools' own declared `sdk: ^3.10.0-0` — `InterfaceAddress`, added in Dart
3.13. Upstream gets away with that because flutter_tools is only ever compiled
by its own bundled Dart, whereas a `dart_binary` here compiles with rules_dart's
toolchain. Without the cut the generator cannot build against a rules_dart older
than Dart 3.13, and *with* it the subset honestly matches the SDK constraint it
declares. When rules_dart ships a newer Dart, nothing here needs undoing.

The files under `patches/` are those seven cuts, one for each source file
cut: `io.patch` is the seventh, and the other five carry the six import edges
between them. `gen_l10n.dart`'s comes in two versions, for generators before
and from Flutter 3.50.2 (see `_GEN_L10N_PATCH`). They are overwhelmingly
deletions, which is deliberate: a deletion that no longer applies is a loud
failure, where a rewrite would quietly drift.

### What a Flutter version bump must re-check

1. **The tarball `sha256`.** Bumping `flutter_version` without bumping
   `sha256` fails the download. That is the intended signal, not a bug.
2. **The patches.** `repository_ctx.patch` refuses to apply a diff whose
   context has moved. Re-derive the cuts against the new release rather than
   forcing them.
3. **Undeclared runtime reads.** The import graph is not the whole story:
   before the cuts, `generateLocalizations` *read `pubspec.yaml` at run time*
   to mirror its line endings, which no static analysis surfaces. That read is
   patched out (output is always LF, because keying build output off a file
   that is not a declared action input makes it host-dependent). Flutter 3.50.2
   added a second, of the package's dependencies, to choose the localizations
   package it imports; the rule's `localizations_package` stands in for it. A
   new release may introduce another such read — the symptom is a `PathNotFoundException`
   for a file the action never declared.
4. **The pub pins** in `gen_l10n/pubspec.yaml`, against the new release's
   `packages/flutter_tools/pubspec.yaml`.
5. **Newly adopted `dart:io` APIs.** flutter_tools is compiled by its own
   bundled Dart and so may use APIs newer than the Dart a `dart_binary` gets.
   The symptom is a compile error naming a missing `dart:io` type. The fix is
   another dead-code cut, not a toolchain workaround — see the seventh patch.
"""

load("@rules_dart//dart:digest.bzl", "pinned_sha256")
load("//flutter/private:artifact_urls.bzl", "flutter_source_tarball_url")
load("//flutter/private:flutter_pub_index.bzl", "library_label", "read_index")
load("//flutter/private:framework_source.bzl", "framework_root", "read_framework", "unusable_message", "write_failing_stub")
load("//flutter/private:package_metadata_content.bzl", "METADATA_TARGET_NAME")

visibility("//flutter/...")

# The exact closure of `src/localizations/gen_l10n.dart` once the six import
# edges are cut. Listed explicitly rather than globbed: the subset boundary is
# the whole point of this repository, so it is stated, not inferred. Files the
# tarball carries beyond this list stay on disk and are simply not sources.
_SUBSET_SRCS = [
    "lib/src/base/async_guard.dart",
    "lib/src/base/common.dart",
    "lib/src/base/context.dart",
    "lib/src/base/exit.dart",
    "lib/src/base/file_system.dart",
    "lib/src/base/io.dart",
    "lib/src/base/logger.dart",
    "lib/src/base/platform.dart",
    "lib/src/base/process.dart",
    "lib/src/base/signals.dart",
    "lib/src/base/terminal.dart",
    "lib/src/base/utils.dart",
    "lib/src/convert.dart",
    "lib/src/features.dart",
    "lib/src/localizations/gen_l10n.dart",
    "lib/src/localizations/gen_l10n_templates.dart",
    "lib/src/localizations/gen_l10n_types.dart",
    "lib/src/localizations/language_subtag_registry.dart",
    "lib/src/localizations/localizations_utils.dart",
    "lib/src/localizations/message_parser.dart",
]

# Pub packages the subset imports, in the hub the root module resolves from
# `//flutter/private/gen_l10n:pubspec.lock`.
_SUBSET_DEPS = ["file", "intl", "meta", "path", "process", "stack_trace", "yaml"]

# `gen_l10n.dart` takes one of two cuts. From Flutter 3.50.2 the generator
# chooses the localizations package it imports by the package's dependencies,
# which it reads from `pubspec.yaml`; `gen_l10n.patch` takes the package from
# the rule's `localizations_package` instead, and adds `none`. An earlier
# generator always imports `flutter_localizations`, and
# `gen_l10n_before_ui_packages.patch` refuses any other value. The source decides, not the version: a framework source may
# be any commit. Both apply to 3.50.2's source, so trying them in turn would
# not tell the two apart.
_GEN_L10N_PATCH = Label("//flutter/private/gen_l10n/patches:gen_l10n.patch")
_GEN_L10N_BEFORE_UI_PACKAGES_PATCH = Label("//flutter/private/gen_l10n/patches:gen_l10n_before_ui_packages.patch")

_PATCHES = [
    Label("//flutter/private/gen_l10n/patches:localizations_utils.patch"),
    Label("//flutter/private/gen_l10n/patches:signals.patch"),
    Label("//flutter/private/gen_l10n/patches:process.patch"),
    Label("//flutter/private/gen_l10n/patches:features.patch"),
    Label("//flutter/private/gen_l10n/patches:io.patch"),
]

def _flutter_gen_l10n_repo_impl(repository_ctx):
    version = repository_ctx.attr.flutter_version

    if repository_ctx.attr.framework_json:
        unusable = unusable_message(repository_ctx)
        if unusable:
            write_failing_stub(repository_ctx, ["gen_l10n"], unusable)
            return None

        # A framework source: the files of the subset, copied (the patches
        # below rewrite them, which a link would do to the source itself).
        version = read_framework(repository_ctx)["version"]
        tools = framework_root(repository_ctx).get_child("packages").get_child("flutter_tools")
        for src in _SUBSET_SRCS:
            repository_ctx.file(src, repository_ctx.read(repository_ctx.path(str(tools) + "/" + src)))
    else:
        repository_ctx.download_and_extract(
            url = flutter_source_tarball_url(version),
            sha256 = pinned_sha256(version + ".tar.gz", repository_ctx.attr.sha256),
            stripPrefix = "flutter-{version}/packages/flutter_tools".format(version = version),
        )

    # `-p1` strips the leading `a/`, leaving the `lib/src/...` paths the
    # stripped tarball already uses. A patch that no longer applies stops the
    # build — see this file's header on bumping Flutter.
    chooses_ui_package = "_kMaterialUiPackage" in repository_ctx.read("lib/src/localizations/gen_l10n.dart")
    gen_l10n_patch = _GEN_L10N_PATCH if chooses_ui_package else _GEN_L10N_BEFORE_UI_PACKAGES_PATCH
    for patch in [gen_l10n_patch] + _PATCHES:
        repository_ctx.patch(repository_ctx.path(patch), strip = 1)

    srcs = "\n".join(['        "%s",' % s for s in _SUBSET_SRCS])
    if not repository_ctx.attr.index:
        fail((
            "Flutter's localization generator (`@flutter_gen_l10n`) builds with the packages " +
            "a pubspec.lock resolves ({}), and no module declares one: add " +
            "`flutter_pub.from_lock(...)` to your MODULE.bazel."
        ).format(", ".join(["`{}`".format(d) for d in _SUBSET_DEPS])))
    index = read_index(repository_ctx)
    deps = "\n".join([
        '        "%s",' % library_label(index, d)
        for d in _SUBSET_DEPS
    ])

    repository_ctx.file("BUILD.bazel", """\
load("@rules_dart//dart:defs.bzl", "dart_library", "dart_package_metadata")

dart_package_metadata(
    name = "{metadata}",
    package_name = "flutter_gen_l10n",
)

# The gen-l10n generator carved out of flutter_tools {version}. See
# rules_flutter's flutter_gen_l10n_repo.bzl for what was cut and why, and for
# what a Flutter bump has to re-check.
dart_library(
    name = "gen_l10n",
    srcs = [
{srcs}
    ],
    package = ":{metadata}",
    deps = [
{deps}
    ],
    runtime_independent = True,
    visibility = ["//visibility:public"],
)
""".format(version = version, srcs = srcs, deps = deps, metadata = METADATA_TARGET_NAME))

    # A framework source may be a local checkout; a release is a pinned download.
    return repository_ctx.repo_metadata(reproducible = not repository_ctx.attr.framework_json)

flutter_gen_l10n_repo = repository_rule(
    implementation = _flutter_gen_l10n_repo_impl,
    attrs = {
        "flutter_version": attr.string(
            doc = "Flutter release whose flutter_tools the generator is taken from. Unused with `framework_json`.",
        ),
        "framework_json": attr.label(
            doc = "The `flutter_framework.json` of a framework source whose flutter_tools the generator is taken from.",
            allow_single_file = True,
        ),
        "index": attr.label(
            doc = "The index of the locks the library's dependencies are planned against (`index_label`).",
        ),
        "sha256": attr.string(
            doc = "Checksum of the Flutter source tarball — an unpinned " +
                  "fetch would let the generator's code change under a fixed " +
                  "Flutter version. Guaranteed non-empty by the caller: " +
                  "extensions.bzl reads it through `flutter_source_sha256()`, " +
                  "which refuses a version with no recorded checksum.",
        ),
        "_patches": attr.label_list(
            default = [_GEN_L10N_PATCH, _GEN_L10N_BEFORE_UI_PACKAGES_PATCH] + _PATCHES,
            doc = "Declared so a patch edit refetches the repository.",
        ),
    },
    doc = "Vendors the `flutter gen-l10n` generator as a buildable dart_library.",
)
