"""`flutter_pub.annotation(<platform>_library = ...)`: one platform's plugin library replaced.

The generated plugin keeps its registration and its other platforms; the
annotated platform's `flutter_plugin_platform` names the replacement, or, on
Android, the `android/` package's `:lib` is it. What cannot be replaced is
refused naming the package and the attribute, and an Apple library, annotated
or written by hand, is checked to be the module the plugin registrant imports.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//flutter:defs.bzl", "dart_package_metadata", "flutter_plugin", "flutter_plugin_platform")
load("//flutter:providers.bzl", "FlutterPluginPlatformInfo")
load("//flutter/private:flutter_apple_plugin_library.bzl", "flutter_apple_plugin_library")
load("//flutter/private:flutter_plugin_platform.bzl", "flutter_annotated_plugin_platform")
load(
    "//flutter/private:flutter_pub_package.bzl",
    "library_override_error",
    "make_android_library_alias_content",
    "make_flutter_member_build_content",
)

_LABEL = "@@//third_party:rusty_linux"

def _member_names_the_replacement_test_impl(ctx):
    env = unittest.begin(ctx)
    content = make_flutter_member_build_content(
        name = "rusty",
        language_version = "3.4",
        code_assets = [],
        unreplaced_hook = "",
        plugin_platforms = {
            "android": {"pluginClass": "RustyPlugin", "package": "dev.rusty"},
            "ios": {"pluginClass": "RustyPlugin"},
            "linux": {"pluginClass": "RustyPlugin"},
            "macos": {"ffiPlugin": True},
        },
        apple_libs = {"ios": "@flutter_pub_apple__rusty//:rusty_apple_ios"},
        unbuilt_native_code = {"macos": "macos message"},
        has_android_lib = True,
        libraries = {"android": "@@//third_party:rusty_android", "linux": _LABEL},
    )

    # The annotated platform names the replacement, saying so; the others
    # are as generated, the stand-in of unbuilt native code included.
    for part in [
        'load("@rules_flutter//flutter/private:generated_repos.bzl", "flutter_annotated_plugin_platform")',
        'load("@rules_flutter//flutter/private:generated_repos.bzl", "flutter_plugin_platform")',
        'flutter_annotated_plugin_platform(\n    name = "plugin_linux",\n    annotated_package = "rusty",\n    lib = "@@//third_party:rusty_linux",\n    platform = "linux",\n    plugin_class = "RustyPlugin",\n)',
        'flutter_plugin_platform(\n    name = "plugin_ios",\n    lib = "@flutter_pub_apple__rusty//:rusty_apple_ios",',
        'flutter_plugin_platform(\n    name = "plugin_macos",\n    ffi_plugin = True,\n    lib = ":rusty_apple_macos",',
        # Android's library is the `android/` package's, whatever builds it,
        # which its platform checks.
        '"@platforms//os:android": ["//android:lib"]',
        'flutter_annotated_plugin_platform(\n    name = "plugin_android",\n    annotated_package = "rusty",\n    lib = "//android:lib",\n    package = "dev.rusty",\n    platform = "android",',
    ]:
        asserts.true(env, part in content, "%r not in:\n%s" % (part, content))
    asserts.false(env, "flutter_linux_plugin_library(" in content, content)
    asserts.false(env, 'name = "rusty_linux"' in content, content)
    return unittest.end(env)

_member_names_the_replacement_test = unittest.make(_member_names_the_replacement_test_impl)

def _android_alias_test_impl(ctx):
    env = unittest.begin(ctx)
    content = make_android_library_alias_content("@@//third_party:rusty_android")
    asserts.true(env, 'alias(\n    name = "lib",\n    actual = "@@//third_party:rusty_android",' in content, content)
    asserts.false(env, "load(" in content, content)
    return unittest.end(env)

_android_alias_test = unittest.make(_android_alias_test_impl)

def _refusals_test_impl(ctx):
    env = unittest.begin(ctx)
    libs = {"linux": _LABEL}
    asserts.equals(env, None, library_override_error("p", libs, False, ["linux", "web"]))
    asserts.equals(env, None, library_override_error("p", {}, True, None))

    message = library_override_error("p", libs, True, ["linux"])
    asserts.true(env, '`flutter_pub.annotation(package = "p", linux_library = "%s")`' % _LABEL in message, message)
    asserts.true(env, "plugin overlay of p" in message, message)

    message = library_override_error("p", libs, False, None)
    asserts.true(env, "linux_library" in message and "p is not a Flutter plugin" in message, message)

    message = library_override_error("p", {"windows": _LABEL}, False, ["linux", "web"])
    asserts.true(env, "windows_library" in message and "lists no `windows` under `flutter.plugin.platforms` (linux, web)" in message, message)
    return unittest.end(env)

_refusals_test = unittest.make(_refusals_test_impl)

def _fails_with(message):
    def impl(ctx):
        env = analysistest.begin(ctx)
        asserts.expect_failure(env, message)
        return analysistest.end(env)

    return impl

_not_a_plugin_library_test = analysistest.make(
    _fails_with('`flutter_pub.annotation(package = "fixture", macos_library = ...)` names'),
    expect_failure = True,
)

_other_module_test = analysistest.make(
    _fails_with('whose module is `other`, and the plugin registrant imports `fixture`, the module of fixture\'s `FixturePlugin`. Give the library `module_name = "fixture"`.'),
    expect_failure = True,
)

_handwritten_other_module_test = analysistest.make(
    _fails_with(
        "@@//flutter/tests:library_annotation_test_handwritten_other_macos, its macOS platform, takes " +
        "@@//flutter/tests:library_annotation_test_fixture_other_apple_macos, whose module is `other`, " +
        'and the plugin registrant imports `fixture`, the module of fixture\'s `FixturePlugin`. Give the library `module_name = "fixture"`.',
    ),
    expect_failure = True,
)

def _handwritten_module_test_impl(ctx):
    env = analysistest.begin(ctx)
    analysistest.target_under_test(env)  # Analysed without failing.
    return analysistest.end(env)

_handwritten_module_test = analysistest.make(_handwritten_module_test_impl)

def _the_module_test_impl(ctx):
    env = analysistest.begin(ctx)
    lib = analysistest.target_under_test(env)[FlutterPluginPlatformInfo].lib
    asserts.equals(env, "library_annotation_test_fixture_apple_macos", lib.label.name)
    return analysistest.end(env)

_the_module_test = analysistest.make(_the_module_test_impl)

_SRC = "apple_plugin_fixture/Sources/fixture"

def library_annotation_test_suite(name):
    """The tests, and the fixture targets they analyse.

    Args:
        name: Suite name.
    """
    _member_names_the_replacement_test(name = name + "_member_names_the_replacement")
    _android_alias_test(name = name + "_android_alias")
    _refusals_test(name = name + "_refusals")

    # An annotated macOS library: the plugin's module, another module, and
    # something that is not a plugin library at all. Only a macOS build
    # analyses a macOS library.
    macos = ["@platforms//os:macos"]
    for suffix, module in [("", "fixture"), ("_other", "other")]:
        flutter_apple_plugin_library(
            name = "%s_fixture%s_apple_macos" % (name, suffix),
            srcs = native.glob([_SRC + "/**/*.m", _SRC + "/**/*.h"]),
            includes = [_SRC, _SRC + "/include/fixture"],
            module_name = module,
            platform = "macos",
        )
    native.filegroup(name = name + "_not_a_library", srcs = [], tags = ["manual"])
    for suffix, lib in [("", "_fixture_apple_macos"), ("_other", "_fixture_other_apple_macos"), ("_filegroup", "_not_a_library")]:
        flutter_annotated_plugin_platform(
            name = "%s_macos%s" % (name, suffix),
            platform = "macos",
            lib = ":" + name + lib,
            plugin_class = "FixturePlugin",
            annotated_package = "fixture",
            tags = ["manual"],
        )
    _the_module_test(
        name = name + "_the_module",
        target_under_test = ":%s_macos" % name,
        target_compatible_with = macos,
    )
    _other_module_test(
        name = name + "_other_module",
        target_under_test = ":%s_macos_other" % name,
        target_compatible_with = macos,
    )
    _not_a_plugin_library_test(
        name = name + "_not_a_plugin_library",
        target_under_test = ":%s_macos_filegroup" % name,
        target_compatible_with = macos,
    )

    # A plugin written by hand names its platform's library without an
    # annotation, and the registrant imports the plugin by its package's name
    # all the same.
    dart_package_metadata(name = name + "_fixture_metadata", package_name = "fixture")
    for suffix, lib in [("", "_fixture_apple_macos"), ("_other", "_fixture_other_apple_macos")]:
        flutter_plugin_platform(
            name = "%s_handwritten%s_macos" % (name, suffix),
            platform = "macos",
            lib = ":" + name + lib,
            plugin_class = "FixturePlugin",
            tags = ["manual"],
        )
        flutter_plugin(
            name = "%s_handwritten%s" % (name, suffix),
            package = ":%s_fixture_metadata" % name,
            platforms = [":%s_handwritten%s_macos" % (name, suffix)],
            tags = ["manual"],
        )
    _handwritten_module_test(
        name = name + "_handwritten_module",
        target_under_test = ":%s_handwritten" % name,
        target_compatible_with = macos,
    )
    _handwritten_other_module_test(
        name = name + "_handwritten_other_module",
        target_under_test = ":%s_handwritten_other" % name,
        target_compatible_with = macos,
    )

    native.test_suite(
        name = name,
        tests = [
            name + "_member_names_the_replacement",
            name + "_android_alias",
            name + "_refusals",
            name + "_the_module",
            name + "_other_module",
            name + "_not_a_plugin_library",
            name + "_handwritten_module",
            name + "_handwritten_other_module",
        ],
    )
