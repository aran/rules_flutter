"""Analysis tests for the golden comparator a `flutter_test` stages beside its bootstrap.

The comparator is staged as a copy, so the kernel compile finds a file on
disk, as it would not find a symlink on Windows. A target without
`package:flutter_test` stages none.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//flutter/private:flutter_test.bzl", "flutter_test")

_MAIN = "lib/web_fixture_main.dart"
_FAKE_FLUTTER_TEST = "//flutter/tests/flutter_test_golden_fixture/fake_flutter_test"
_FAKE_TEST_API = "//flutter/tests/flutter_test_analyze_fixture/fake_test_api"

def _staged(env):
    return [
        a
        for a in analysistest.target_actions(env)
        for f in a.outputs.to_list()
        if f.basename.endswith(".golden_comparator.dart")
    ]

def _staged_as_a_copy_impl(ctx):
    env = analysistest.begin(ctx)
    staged = _staged(env)
    asserts.equals(env, 1, len(staged), "one action stages the comparator: %s" % staged)
    if staged:
        asserts.equals(env, "TemplateExpand", staged[0].mnemonic, "the comparator is copied, not symlinked")
        inputs = [f.short_path for f in staged[0].inputs.to_list()]
        asserts.true(env, any([p.endswith("goldens/comparator.dart") for p in inputs]), "it copies the comparator: %s" % inputs)
    return analysistest.end(env)

_staged_as_a_copy_test = analysistest.make(_staged_as_a_copy_impl)

def _not_staged_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.equals(env, [], _staged(env), "a target without package:flutter_test stages no comparator")
    return analysistest.end(env)

_not_staged_test = analysistest.make(_not_staged_impl)

def flutter_test_golden_test_suite(name):
    """The fixtures and the analysis tests over them.

    The fixtures are `manual` and never built: the tests read declared actions.

    Args:
        name: Prefix for the generated test targets and the suite itself.
    """
    flutter_test(
        name = "_golden_with_flutter_test",
        package = ":pubspec-metadata",
        main = _MAIN,
        tags = ["manual"],
        deps = [_FAKE_FLUTTER_TEST],
    )
    flutter_test(
        name = "_golden_with_test_api",
        package = ":pubspec-metadata",
        main = _MAIN,
        tags = ["manual"],
        deps = [_FAKE_TEST_API],
    )
    _staged_as_a_copy_test(
        name = name + "_staged_as_a_copy",
        target_under_test = ":_golden_with_flutter_test.program",
    )
    _not_staged_test(
        name = name + "_not_staged",
        target_under_test = ":_golden_with_test_api.program",
    )
    native.test_suite(
        name = name,
        tests = [
            name + "_staged_as_a_copy",
            name + "_not_staged",
        ],
    )
