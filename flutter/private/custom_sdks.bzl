"""Which SDKs the root module declares with the tags that replace part of a release, or all of it, and which one it builds with.

The rules every toolchain extension's SDK tags follow are rules_dart's
(`@rules_dart//dart:custom_sdks.bzl`); what is here is which tags declare an
SDK in the `flutter` extension, and the repositories a checkout is made of.
"""

load("@rules_dart//dart:custom_sdks.bzl", _custom_sdks = "custom_sdks")

visibility("//flutter/...")

# The tags, each one form of SDK: its attributes are what that form needs.
CUSTOM_SDK_TAGS = ["custom_framework", "custom_engine", "custom_sdk", "checkout"]

def checkout_repo_names(name):
    """The repositories of the checkout SDK `name`: its framework source and its engine source."""
    return struct(
        framework = name + "_checkout_framework",
        engine = name + "_checkout_engine",
    )

def _no_check(_tag, _declared):
    # Bazel checks the attributes of these tags: what each form needs is
    # mandatory.
    return None

def custom_sdks(modules, release_names, default_name):
    """The custom SDKs the modules declare and the SDK the root chooses, or why the module graph cannot have them.

    Args:
        modules: The modules, as `module_ctx.modules` gives them: each with
            `name`, `is_root` and a `tags` list for `use_sdk` and for each of
            `CUSTOM_SDK_TAGS`.
        release_names: The names a `flutter.toolchain` declares, in any module.
        default_name: The name of the release every module may ask a version of.

    Returns:
        A struct: `sdks`, each name's `struct(kind, tag)`, where `kind` is the
        tag's name in `CUSTOM_SDK_TAGS`; `use`, the name `flutter.use_sdk`
        gives, or None; and `error`, None or why the tags cannot stand.
    """
    return _custom_sdks(
        modules,
        extension = "flutter",
        sdk = "Flutter SDK",
        checks = {kind: _no_check for kind in CUSTOM_SDK_TAGS},
        release_tag = "toolchain",
        release_names = release_names,
        default_name = default_name,
    )
