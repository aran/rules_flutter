"""Unit tests for `root_annotations`: the `flutter_pub.annotation` tags only the root module may use."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:pub_settings.bzl", "root_annotations", "unknown_annotation")

_MAVEN = "@@maven//:"

def _annotating_module(name, is_root, *tags):
    return struct(name = name, is_root = is_root, tags = struct(annotation = list(tags)))

def _tag(package, android_deps = [], build_config_fields = {}, **libraries):
    return struct(package = package, android_deps = [_MAVEN + d for d in android_deps], build_config_fields = build_config_fields, **libraries)

def _the_root_annotates_packages_test_impl(ctx):
    env = unittest.begin(ctx)

    a = root_annotations([
        _annotating_module("root", True, _tag("p", ["x", "y"]), _tag("q", build_config_fields = {"LIBRARY_VERSION": '"1.0"'})),
        _annotating_module("dep", False),
    ], _MAVEN)
    asserts.equals(env, None, a.error)
    asserts.equals(env, {"p": {"android_deps": ["@@maven//:x", "@@maven//:y"], "build_config_fields": {}, "libraries": {}}, "q": {"android_deps": [], "build_config_fields": {"LIBRARY_VERSION": '"1.0"'}, "libraries": {}}}, a.by_package)

    asserts.equals(env, None, unknown_annotation(a.by_package, ["p", "q"]))
    message = unknown_annotation(a.by_package, ["q"])
    asserts.true(env, '"p"' in message and "no `flutter_pub.from_lock` lock lists" in message, message)

    return unittest.end(env)

the_root_annotates_packages_test = unittest.make(_the_root_annotates_packages_test_impl)

def _annotation_refusals_test_impl(ctx):
    env = unittest.begin(ctx)

    a = root_annotations([_annotating_module("root", True), _annotating_module("dep", False, _tag("p"))], _MAVEN)
    asserts.true(env, "Module `dep` uses `flutter_pub.annotation`" in a.error, a.error)

    a = root_annotations([_annotating_module("root", True, _tag("p"), _tag("p"))], _MAVEN)
    asserts.true(env, "annotates the package `p` more than once" in a.error, a.error)

    a = root_annotations([_annotating_module("root", True, struct(package = "p", android_deps = ["@@other//:x"]))], _MAVEN)
    asserts.true(env, "not an artifact of `@rules_flutter_maven`" in a.error, a.error)

    return unittest.end(env)

annotation_refusals_test = unittest.make(_annotation_refusals_test_impl)

def _libraries_by_platform_test_impl(ctx):
    env = unittest.begin(ctx)

    # Each `<platform>_library` given is that platform's, as the label's
    # canonical string; the others stay generated.
    a = root_annotations([_annotating_module("root", True, _tag(
        "p",
        android_library = Label("//flutter/tests:android_lib"),
        macos_library = Label("//flutter/tests:macos_lib"),
        ios_library = None,
    ))], _MAVEN)
    asserts.equals(env, None, a.error)
    asserts.equals(env, {
        "android": str(Label("//flutter/tests:android_lib")),
        "macos": str(Label("//flutter/tests:macos_lib")),
    }, a.by_package["p"]["libraries"])

    # The Android replacement brings its own dependencies: what adds to the
    # generated library cannot go with it.
    for given, field in [({"android_deps": ["x"]}, "android_deps"), ({"build_config_fields": {"F": "1"}}, "build_config_fields")]:
        a = root_annotations([_annotating_module("root", True, _tag("p", android_library = Label("//:x"), **given))], _MAVEN)
        asserts.true(env, a.error and '`flutter_pub.annotation(package = "p")` gives `android_library` and `%s`' % field in a.error, a.error)

    # Another platform's replacement may go with them.
    a = root_annotations([_annotating_module("root", True, _tag("p", ["x"], ios_library = Label("//:x")))], _MAVEN)
    asserts.equals(env, None, a.error)
    return unittest.end(env)

libraries_by_platform_test = unittest.make(_libraries_by_platform_test_impl)

def pub_settings_test_suite(name):
    unittest.suite(
        name,
        the_root_annotates_packages_test,
        annotation_refusals_test,
        libraries_by_platform_test,
    )
