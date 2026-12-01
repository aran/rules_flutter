"""The repository holding the Flutter SDK packages' files, and nothing generated.

A Flutter SDK package (`flutter_test`, `integration_test`, ...) is
`packages/<name>` of the pinned Flutter source. Its source repository
(`flutter_pub_package`, or `flutter_framework_package` for `package:flutter`)
generates its build from rules_flutter's and rules_dart's Starlark, so the cache
key Bazel stores that repository under changes with every edit to that
Starlark. Were the package's files stored in it, Bazel's repository contents
cache would keep another copy of them for each. So they are kept in a
repository of their own, defined here with only the fetching code loaded, which
the source repository links in with rules_dart's `link_pub_files`, as it does a
hosted or git package's (`pub_archive_files`, `pub_git_files`).

The source tarball holds the whole monorepo, engine included, so an extraction
from it reads all of it, however little it keeps. `flutter_source_packages`
extracts all of `packages/` once per release, and marks each package's
directory as a pub files root (`write_pub_files_root`), so a build that uses
several SDK packages reads the tarball once rather than once for each, and each
package is linked from there, by `pub_files_label(repo, "packages/<name>")`.

Keep this file's loads to the fetching code: each `.bzl` it loads is part of
the key of every release's packages.
"""

load("@rules_dart//dart:digest.bzl", "pinned_sha256")
load("@rules_dart//dart/pub:pub_files_root.bzl", "write_pub_files_root")
load("//flutter/private:artifact_urls.bzl", "flutter_source_tarball_url")

visibility("//flutter/...")

def _flutter_source_packages_impl(rctx):
    # The tarball is the one every consumer of the framework source fetches,
    # pinned to the same digest, so Bazel's repository cache serves it to all
    # of them from one download. Only `packages/` is extracted.
    version = rctx.attr.flutter_version
    rctx.download_and_extract(
        url = flutter_source_tarball_url(version),
        sha256 = pinned_sha256(version + ".tar.gz", rctx.attr.sha256),
        stripPrefix = "flutter-{}/packages".format(version),
        output = "packages",
    )
    rctx.file("BUILD.bazel", "")

    # Only what `packages` lists, the release's own list, is a root: the
    # extension declares a source repository for no other package, and tells
    # a lock's build of the release that it lacks the package
    # (`missing_sdk_package_message`).
    for name in rctx.attr.packages:
        write_pub_files_root(rctx, directory = "packages/" + name)
    return rctx.repo_metadata(reproducible = True)

flutter_source_packages = repository_rule(
    implementation = _flutter_source_packages_impl,
    attrs = {
        "flutter_version": attr.string(
            doc = "The Flutter version whose pinned source tarball holds the packages.",
            mandatory = True,
        ),
        "sha256": attr.string(
            doc = "The recorded digest of that tarball (`flutter_source_sha256`).",
            mandatory = True,
        ),
        "packages": attr.string_list(
            doc = "The packages under `packages/` of that source (`flutter_sdk_packages`), each of which " +
                  "is a pub files root, for a source repository to link from.",
            mandatory = True,
        ),
    },
    doc = "Extracts `packages/` of the pinned Flutter source once, each of the release's packages a pub files root for `flutter_pub_package` to link from.",
)
