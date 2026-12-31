"""Tests of when an application's link hooks run.

A hook can refuse the program, so each must run wherever the application is
built. It reads what the release compile records, so running it compiles the
whole program: a target that only names an application, to analyse it or read
its sources, must not run it. What a hook does to what ships is
`e2e/packages/package_assets`' to show.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

_FIXTURE = "//flutter/tests/link_hook_fixture:"

_RELEASE = {"//command_line_option:compilation_mode": "opt"}

# The output directory of the fixture package's hook, which the hook's action
# always writes.
_HOOK_OUTPUT = "_program_assets/link_hook_fixture.data"

def _hook_outputs(files):
    return [f for f in files.to_list() if f.path.endswith(_HOOK_OUTPUT)]

def _application_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    actions = analysistest.target_actions(env)
    hooks = [a for a in actions if a.mnemonic == "DartLinkHook"]
    asserts.equals(env, 1, len(hooks), "the package's hook has one action")

    # Bazel runs a target's validations for whatever depends on it.
    asserts.equals(
        env,
        [],
        _hook_outputs(target[OutputGroupInfo]._validation),
        "naming the application does not run its hooks",
    )

    # Building the application does: from its default outputs, through the
    # actions that make them, to the hook's output.
    makers = {f: a for a in actions for f in a.outputs.to_list()}
    bundles = [a for a in actions if a.mnemonic == "FlutterAssetBundle"]
    asserts.equals(env, 1, len(bundles), "one asset bundle")
    if bundles:
        asserts.equals(env, 1, len(_hook_outputs(bundles[0].inputs)), "the asset bundle reads the hook's output")
        assets = bundles[0].outputs.to_list()[0]
        defaults = target[DefaultInfo].files.to_list()
        asserts.true(
            env,
            assets in defaults or any([
                assets in makers[f].inputs.to_list()
                for f in defaults
                if f in makers
            ]),
            "the default outputs hold the asset bundle: %s" % defaults,
        )
    return analysistest.end(env)

_application_test = analysistest.make(_application_impl, config_settings = _RELEASE)

def _android_impl(ctx):
    env = analysistest.begin(ctx)
    packaging = [a for a in analysistest.target_actions(env) if a.mnemonic == "FlutterAndroidNativeLibs"]
    asserts.equals(env, 1, len(packaging), "one packaging action")
    if packaging:
        asserts.equals(
            env,
            1,
            len(_hook_outputs(packaging[0].inputs)),
            "an ABI's libraries are packaged once its hooks have run",
        )
    return analysistest.end(env)

_android_test = analysistest.make(
    _android_impl,
    config_settings = _RELEASE | {
        "//command_line_option:platforms": str(Label("@rules_android//:arm64-v8a")),
    },
)

def link_hooks_test_suite(name):
    """Declares the tests.

    Args:
        name: The test_suite name.
    """
    _application_test(
        name = name + "_native",
        target_under_test = _FIXTURE + "app",
    )
    _application_test(
        name = name + "_web",
        target_under_test = _FIXTURE + "web",
    )

    # An APK of several ABIs takes the asset bundle of one, and the libraries
    # of each.
    _android_test(
        name = name + "_android",
        target_under_test = _FIXTURE + "android_bundle",
        target_compatible_with = ["@platforms//os:macos"],
    )
    native.test_suite(
        name = name,
        tests = [name + "_native", name + "_web", name + "_android"],
    )
