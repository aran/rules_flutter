"""Unit tests for the library repository of a built pub package.

A package's library is its dependency cycle built as one target (Bazel has no
cycles; pub does). What is decided here, away from a fetch: which repository
and target another package depends on, what the library's BUILD file says,
and that an overlay cannot be part of a cycle.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:flutter_pub_index.bzl", "INDEX_REPO", "library_label", "library_repo", "source_repo")
load("//flutter/private:flutter_pub_library_repo.bzl", "make_alias_build_content", "make_cycle_member_build_content", "make_library_build_content", "overlay_in_cycle_error", "unsupplied_dependency_error")

def _repositories_are_named_by_their_part_test_impl(ctx):
    env = unittest.begin(ctx)

    asserts.equals(env, "flutter_pub__dio", source_repo("dio"))
    asserts.equals(env, "flutter_pub_lib__dio", library_repo("dio"))
    asserts.equals(env, "flutter_pub_index", INDEX_REPO)

    # A built package is depended on through its library; the lock's other
    # entries (package:flutter, a stub) are their own.
    index = struct(built = {"dio": True}, other = {"flutter": True}, sdk_packages = {"flutter": True}, main_prefix = "flutter_pub", sdk_prefix = "flutter_pub", via_hub = False, sdk_hubs = {})
    asserts.equals(env, "@flutter_pub_lib__dio//:dio", library_label(index, "dio"))
    asserts.equals(env, "@flutter_pub__flutter//:flutter", library_label(index, "flutter"))

    # An SDK package of another SDK's framework is in that framework's
    # repositories; a package of any other kind stays the build's. When the
    # SDKs' frameworks differ, a package depending on an SDK package reaches the
    # hub's alias, which follows the selected SDK.
    other_sdk = struct(built = {"dio": True}, other = {"flutter": True}, sdk_packages = {"flutter": True}, main_prefix = "flutter_pub", sdk_prefix = "flutter_pub-local", via_hub = False, sdk_hubs = {})
    asserts.equals(env, "@flutter_pub-local__flutter//:flutter", library_label(other_sdk, "flutter"))
    asserts.equals(env, "@flutter_pub_lib__dio//:dio", library_label(other_sdk, "dio"))
    through_hub = struct(built = {"dio": True}, other = {"flutter": True}, sdk_packages = {"flutter": True}, main_prefix = "flutter_pub", sdk_prefix = "flutter_pub", via_hub = True, sdk_hubs = {"flutter": "deps"})
    asserts.equals(env, "@deps//:flutter", library_label(through_hub, "flutter"))
    asserts.equals(env, "@flutter_pub_lib__dio//:dio", library_label(through_hub, "dio"))

    return unittest.end(env)

repositories_are_named_by_their_part_test = unittest.make(_repositories_are_named_by_their_part_test_impl)

def _a_cycle_is_one_library_over_its_members_test_impl(ctx):
    env = unittest.begin(ctx)

    flutter = make_library_build_content(
        name = "dio",
        members = ["@flutter_pub__dio//:dio", "@flutter_pub__dio_web_adapter//:dio_web_adapter"],
        deps = ["@flutter_pub_lib__path//:path"],
        flutter = True,
        member_dependencies = {"dio_web_adapter": ["dio"], "dio": ["path", "dio_web_adapter"]},
    )
    asserts.true(env, 'load("@rules_flutter//flutter/private:generated_repos.bzl", "flutter_pub_library")' in flutter, flutter)
    asserts.true(env, '\nflutter_pub_library(\n    name = "dio",' in flutter, flutter)
    asserts.true(env, '    members = ["@flutter_pub__dio//:dio", "@flutter_pub__dio_web_adapter//:dio_web_adapter"],' in flutter, flutter)
    asserts.true(env, '    deps = ["@flutter_pub_lib__path//:path"],' in flutter, flutter)

    # Each member's own dependencies, which its plugin's are read from.
    asserts.true(env, '    member_dependencies = {"dio": ["dio_web_adapter", "path"], "dio_web_adapter": ["dio"]},\n' in flutter, flutter)

    # A cycle with nothing of Flutter's is rules_dart's own library.
    dart = make_library_build_content(
        name = "path",
        members = ["@flutter_pub__path//:path"],
        deps = [],
        flutter = False,
    )
    asserts.true(env, 'load("@rules_dart//dart/pub:pub_library.bzl", "pub_library")' in dart, dart)
    asserts.true(env, "\npub_library(\n" in dart, dart)
    asserts.true(env, "    deps = [],\n" in dart, dart)

    return unittest.end(env)

a_cycle_is_one_library_over_its_members_test = unittest.make(_a_cycle_is_one_library_over_its_members_test_impl)

def _a_library_exports_its_members_android_libraries_on_android_test_impl(ctx):
    """A library lists its members' Android libraries under `exports`, on Android only.

    `exports` is the one attribute rules_android's dex aspect follows from the
    library to them, so an APK that depends on the library dexes them.
    """
    env = unittest.begin(ctx)

    content = make_library_build_content(
        name = "dio",
        members = ["@flutter_pub__dio//:dio"],
        deps = [],
        flutter = True,
        android_libs = ["@flutter_pub__dio//android:lib"],
    )
    asserts.true(
        env,
        '    exports = select({\n        "@platforms//os:android": ["@flutter_pub__dio//android:lib"],\n        "//conditions:default": [],\n    }),\n' in content,
        content,
    )

    # No Android library, no attribute: nothing loads an `android/` package.
    asserts.false(env, "exports" in make_library_build_content("dio", ["@flutter_pub__dio//:dio"], [], True), "exports without a library")

    return unittest.end(env)

a_library_exports_its_members_android_libraries_on_android_test = unittest.make(_a_library_exports_its_members_android_libraries_on_android_test_impl)

def _package_test_carries_the_runner_test_impl(ctx):
    """`dart_test` runs tests through the runner on its direct `package:test`."""
    env = unittest.begin(ctx)

    content = make_library_build_content(
        name = "test",
        members = ["@flutter_pub__test//:test"],
        deps = ["@flutter_pub_lib__test_api//:test_api"],
        flutter = False,
    )
    asserts.true(env, '\npub_test_runner(\n    name = "test",' in content, content)
    asserts.true(env, '    library = ":test_library",' in content, content)
    asserts.true(env, '\npub_library(\n    name = "test_library",' in content, content)
    asserts.true(env, '    members = ["@flutter_pub__test//:test"],' in content, content)

    # Any other package is its library alone.
    asserts.false(env, "pub_test_runner" in make_library_build_content("test_api", ["@flutter_pub__test_api//:test_api"], [], False))

    return unittest.end(env)

package_test_carries_the_runner_test = unittest.make(_package_test_carries_the_runner_test_impl)

def _the_others_of_a_cycle_alias_its_library_test_impl(ctx):
    env = unittest.begin(ctx)

    content = make_alias_build_content("dio_web_adapter", "@flutter_pub_lib__dio//:dio")
    asserts.true(env, 'name = "dio_web_adapter",' in content, content)
    asserts.true(env, 'actual = "@flutter_pub_lib__dio//:dio",' in content, content)

    return unittest.end(env)

the_others_of_a_cycle_alias_its_library_test = unittest.make(_the_others_of_a_cycle_alias_its_library_test_impl)

def _package_test_carries_the_runner_when_another_package_owns_its_cycle_test_impl(ctx):
    """`package:test` aliasing its cycle's library still carries the runner `dart_test` uses."""
    env = unittest.begin(ctx)

    content = make_cycle_member_build_content("test", "@flutter_pub_lib__a_test_helper//:a_test_helper")
    asserts.true(env, '\npub_test_runner(\n    name = "test",' in content, content)
    asserts.true(env, '    library = ":test_library",' in content, content)
    asserts.true(env, '\nalias(\n    name = "test_library",' in content, content)
    asserts.true(env, 'actual = "@flutter_pub_lib__a_test_helper//:a_test_helper",' in content, content)

    # Any other package is the alias alone.
    other = make_cycle_member_build_content("dio_web_adapter", "@flutter_pub_lib__dio//:dio")
    asserts.equals(env, make_alias_build_content("dio_web_adapter", "@flutter_pub_lib__dio//:dio"), other)

    return unittest.end(env)

package_test_carries_the_runner_when_another_package_owns_its_cycle_test = unittest.make(_package_test_carries_the_runner_when_another_package_owns_its_cycle_test_impl)

def _an_overlay_in_a_cycle_is_refused_naming_it_and_the_cycle_test_impl(ctx):
    env = unittest.begin(ctx)

    message = overlay_in_cycle_error("jni", ["jni", "jni_helper", "jni_other"])
    asserts.true(env, "package `jni` is built from a plugin overlay" in message, message)
    asserts.true(env, "`jni_helper`, `jni_other`" in message, message)
    asserts.false(env, "with `jni`" in message, message)

    return unittest.end(env)

an_overlay_in_a_cycle_is_refused_naming_it_and_the_cycle_test = unittest.make(
    _an_overlay_in_a_cycle_is_refused_naming_it_and_the_cycle_test_impl,
)

def _a_dependency_no_lock_lists_fails_the_library_naming_it_test_impl(ctx):
    """A package is never built without a dependency its pubspec declares."""
    env = unittest.begin(ctx)

    index = struct(
        built = {"package_config": True, "path": True},
        other = {"flutter": True},
        versions = {"package_config": "3.0.0"},
        version_locks = {"package_config": ["@@//:pubspec.lock"]},
        locks = ["@@//:pubspec.lock", "@@rules_flutter+//:pubspec.lock"],
    )

    # Supplied: a built package, or one of the locks' other entries.
    asserts.equals(env, None, unsupplied_dependency_error(index, {"package_config": ["flutter", "path"]}, ["package_config"]))

    # `package:meta`, declared by package_config 3.0.0, is listed by no lock.
    message = unsupplied_dependency_error(index, {"package_config": ["meta", "path"]}, ["package_config"])
    asserts.true(env, message != None)
    asserts.true(env, "`package_config` 3.0.0 depends on `meta`, which no flutter_pub.from_lock() lock lists" in message, message)
    asserts.true(env, "Locks: @@//:pubspec.lock" in message, message)

    return unittest.end(env)

a_dependency_no_lock_lists_fails_the_library_naming_it_test = unittest.make(_a_dependency_no_lock_lists_fails_the_library_naming_it_test_impl)

def flutter_pub_library_repo_test_suite(name):
    unittest.suite(
        name,
        repositories_are_named_by_their_part_test,
        a_cycle_is_one_library_over_its_members_test,
        a_library_exports_its_members_android_libraries_on_android_test,
        package_test_carries_the_runner_test,
        the_others_of_a_cycle_alias_its_library_test,
        package_test_carries_the_runner_when_another_package_owns_its_cycle_test,
        an_overlay_in_a_cycle_is_refused_naming_it_and_the_cycle_test,
        a_dependency_no_lock_lists_fails_the_library_naming_it_test,
    )
