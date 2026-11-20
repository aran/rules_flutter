"""Repositories for the fixture packages, as `flutter_pub.from_lock` makes them.

Each package is the repositories `flutter_pub.from_lock` makes of a built
package: its fetched files, its source and its library, and the one index over
the packages.
`MODULE.bazel` names the library of each, which is what an application depends
on.
"""

load("@rules_dart//dart/pub:pub_lock_package.bzl", "pub_archive_files", "pub_files_label", "pub_hosted_purl")

# The repository rules `flutter_pub.from_lock` makes a package's repositories
# with, loaded to make our own: there is no public name for them, only the file
# that exports them to rules_flutter's generated repositories.
# buildifier: disable=bzl-visibility
load(
    "@rules_flutter//flutter/private:generated_repos.bzl",
    "INDEX_REPO",
    "files_repo",
    "flutter_pub_index",
    "flutter_pub_library_repo",
    "flutter_pub_package",
    "library_repo",
    "source_repo",
)

_INDEX = "@{}//:index.json".format(INDEX_REPO)

# The packages under `//registry`, with the version of each.
PACKAGES = {
    "fx_asset_borrower": "1.0.0",
    "fx_asset_owner": "1.0.0",
    "fx_dev_only": "1.0.0",
    "fx_dirs": "1.0.0",
    "fx_extra": "1.0.0",
    "fx_flavors": "1.0.0",
    "fx_font_borrower": "1.0.0",
    "fx_font_owner": "1.0.0",
    "fx_licence_dart": "1.0.0",
    "fx_licence_shared": "1.0.0",
    "fx_names": "1.0.0",
    "fx_nolicence": "1.0.0",
    "fx_notices": "1.0.0",
    "fx_platforms": "1.0.0",
    "fx_self_paths": "1.0.0",
    "fx_shader_flavors": "1.0.0",
    "fx_shaders": "1.0.0",
    "fx_variants": "1.0.0",
}

def _pubs_impl(mctx):
    # Resolving a label into the registry fetches it, which is what makes its
    # directory exist to be named in a URL.
    registry = mctx.path(Label("@pub_registry//:registry")).dirname
    checksums = json.decode(mctx.read(Label("@pub_registry//:checksums.json")))
    flutter_pub_index(
        name = INDEX_REPO,
        built = sorted(PACKAGES.keys()),
        other = [],
        sources = {name: "@{}//:BUILD.bazel".format(source_repo(name)) for name in PACKAGES},
    )
    for name, version in PACKAGES.items():
        base_url = "file://" + str(registry)
        pub_archive_files(
            name = files_repo(name),
            package_name = name,
            version = version,
            sha256 = checksums[name],
            base_url = base_url,
        )
        flutter_pub_package(
            name = source_repo(name),
            files = pub_files_label(files_repo(name)),
            files_identity = pub_hosted_purl(name, version, checksums[name], base_url),
            package_name = name,
            index = _INDEX,
        )
        flutter_pub_library_repo(
            name = library_repo(name),
            package_name = name,
            index = _INDEX,
        )
    return mctx.extension_metadata(reproducible = True)

fixture_pubs = module_extension(
    implementation = _pubs_impl,
)
