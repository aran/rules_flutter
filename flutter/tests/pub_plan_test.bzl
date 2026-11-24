"""Unit tests for how `flutter_pub` plans its locks with rules_dart's `plan_pub_locks`.

Which entry of a package is built, which target serves it, and what is refused
is rules_dart's planning, tested there. What is rules_flutter's own is which
packages it supplies itself (`supplied_by_flutter`): every `sdk` entry, the
engine's `sky_engine` and the Flutter SDK's others. These are the cases where
that changes the plan, and what an ignored package's target fails with.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("@rules_dart//dart/pub:pub_lock_package.bzl", "plan_pub_locks")
load("//flutter/private:flutter_unsupported_package.bzl", "ignored_package_message")
load("//flutter/private:lock_entry_kind.bzl", "supplied_by_flutter")

_SHA = "0" * 64
_ROOT = struct(name = "app", is_root = True)
_DEP = struct(name = "dep", is_root = False)

def _lock(module, lock, packages, name = "deps", resolve = {}, build_from_pubspec = [], ignored = {}):
    return struct(
        module = module,
        tag = struct(name = name, lock = Label(lock), resolve = resolve, build_from_pubspec = build_from_pubspec, ignored = ignored),
        packages = packages,
    )

def _hosted(version = "1.0.0"):
    return {"source": "hosted", "version": version, "description": {"sha256": _SHA}}

def _sdk():
    return {"source": "sdk", "version": "0.0.0", "description": "flutter"}

def _path(path):
    return {"source": "path", "version": "0.1.0", "description": {"path": path, "relative": "True"}}

def _plan(locks):
    return plan_pub_locks(locks, "flutter_pub", supplied = supplied_by_flutter, extension = "flutter_pub", runner = "@rules_flutter//flutter/pub")

def _mentions(env, text, fragments):
    for fragment in fragments:
        asserts.true(env, fragment in text, "{} not in {}".format(fragment, text))

def _every_sdk_entry_is_flutter_s_test_impl(ctx):
    env = unittest.begin(ctx)
    plan = _plan([_lock(_ROOT, "//:pubspec.lock", {
        "flutter": _sdk(),
        "flutter_test": _sdk(),
        "sky_engine": _sdk(),
        "meta": _hosted(),
    })])
    asserts.equals(env, [], plan.errors)

    # No SDK entry warns that nothing fetches it: rules_flutter supplies each.
    asserts.equals(env, [], plan.warnings)
    asserts.equals(env, "the Flutter SDK", plan.supplied["flutter"].by)
    asserts.equals(env, "the Flutter SDK", plan.supplied["flutter_test"].by)
    asserts.equals(env, "the Flutter engine", plan.supplied["sky_engine"].by)
    asserts.equals(env, {}, plan.unsupplied)
    asserts.equals(env, {"meta": "1.0.0"}, plan.fetched)
    return unittest.end(env)

def _an_sdk_entry_wins_over_another_lock_s_test_impl(ctx):
    env = unittest.begin(ctx)

    # One lock lists `flutter_test` from the SDK, another (a dependency
    # module's, here) from pub.dev: the SDK's is built for the whole build, and
    # the hosted copy is not fetched, as with a `resolve` target.
    plan = _plan([
        _lock(_ROOT, "//:pubspec.lock", {"flutter_test": _sdk()}),
        _lock(_DEP, "@dep//:pubspec.lock", {"flutter_test": _hosted()}, name = "dep_deps"),
    ])
    asserts.equals(env, [], plan.errors)
    asserts.equals(env, ["flutter_test"], plan.supplied.keys())
    asserts.equals(env, {}, plan.hosted)
    asserts.equals(env, ["flutter_test"], plan.hubs["dep_deps"])
    return unittest.end(env)

def _an_ignored_package_another_lock_lists_is_refused_test_impl(ctx):
    env = unittest.begin(ctx)

    # A package one lock ignores and another lists from pub.dev is refused,
    # naming both locks; so is one another lock lists from the SDK, which
    # rules_flutter supplies.
    ignoring = _lock(_ROOT, "//one:pubspec.lock", {"m": _path("m")}, ignored = {"m": "unused"})
    plan = _plan([ignoring, _lock(_ROOT, "//two:pubspec.lock", {"m": _hosted()}, name = "two")])
    _mentions(env, "\n".join(plan.errors), [
        'Package "m" is ignored by the `flutter_pub.from_lock()` for @@//one:pubspec.lock',
        "and listed by @@//two:pubspec.lock",
    ])
    plan = _plan([ignoring, _lock(_ROOT, "//two:pubspec.lock", {"m": _sdk()}, name = "two")])
    _mentions(env, "\n".join(plan.errors), [
        'Package "m" is supplied by the Flutter SDK, as the lock @@//two:pubspec.lock',
        "`ignored` in the `flutter_pub.from_lock()` for @@//one:pubspec.lock",
    ])
    return unittest.end(env)

def _an_ignored_package_fails_with_its_reason_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        "flutter_pub.from_lock(): package `release_tool` (in //:pubspec.lock) is ignored: run with dart run " +
        "outside Bazel. Something depends on it; remove that dependency, or build the package: name it in " +
        "`resolve` or `build_from_pubspec` instead of `ignored`.",
        ignored_package_message("release_tool", struct(lock_label = "//:pubspec.lock", reason = "run with dart run outside Bazel")),
    )
    return unittest.end(env)

every_sdk_entry_is_flutter_s_test = unittest.make(_every_sdk_entry_is_flutter_s_test_impl)
an_sdk_entry_wins_over_another_lock_s_test = unittest.make(_an_sdk_entry_wins_over_another_lock_s_test_impl)
an_ignored_package_another_lock_lists_is_refused_test = unittest.make(_an_ignored_package_another_lock_lists_is_refused_test_impl)
an_ignored_package_fails_with_its_reason_test = unittest.make(_an_ignored_package_fails_with_its_reason_test_impl)

def pub_plan_test_suite(name):
    unittest.suite(
        name,
        every_sdk_entry_is_flutter_s_test,
        an_sdk_entry_wins_over_another_lock_s_test,
        an_ignored_package_another_lock_lists_is_refused_test,
        an_ignored_package_fails_with_its_reason_test,
    )
