"""A plugin's registration and native library for one platform.

    flutter_plugin_platform(name = "ios", platform = "ios", plugin_class = "AudioSessionPlugin", lib = ":lib_apple")
    flutter_plugin_platform(name = "web", platform = "web", plugin_class = "AudioSessionWeb", file_name = "audio_session_web.dart")
    flutter_plugin(name = "audio_session", platforms = [":ios", ":web"], ...)

Each target is one entry of a pubspec's `flutter: plugin: platforms:`, its
attributes the entry's keys in snake case. Its `lib` is the platform's native
library, analysed only in a build for that platform: a plugin whose iOS and
macOS code is one library (`sharedDarwinSource`) names that library in both.
An Android plugin's Kotlin or Java is the plugin's `exports` instead, the one
attribute rules_android's dexing follows to it.
"""

load("@rules_apple//apple:providers.bzl", "AppleResourceInfo")

# See `flutter_plugin.bzl` for why the internal aspect, and what an upgrade checks.
# buildifier: disable=bzl-visibility
load("@rules_apple//apple/internal/aspects:resource_aspect.bzl", "apple_resource_aspect")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("@rules_java//java/common:java_info.bzl", "JavaInfo")
load("@rules_swift//swift:swift.bzl", "SwiftInfo", "swift_clang_module_aspect")
load("//flutter:providers.bzl", "FlutterPluginPlatformInfo")
load("//flutter/private:constants.bzl", "PLUGIN_PLATFORMS")
load("//flutter/private:flutter_apple_plugin_library.bzl", "module_headers_aspect")
load("//flutter/private:flutter_desktop_plugin_info.bzl", "FlutterLinuxPluginInfo", "FlutterWindowsPluginInfo")
load("//flutter/private:swiftpm_app_settings.bzl", "FlutterSwiftPMAppLibraryInfo")
load("//flutter/private:unbuilt_native_code.bzl", "FlutterUnbuiltNativeCodeInfo", "PLATFORM_NAMES")

visibility("//flutter/...")

# The platforms whose native library is `lib`, and what it provides there.
_LIB_PROVIDERS = {
    "ios": ([CcInfo, FlutterSwiftPMAppLibraryInfo], "a `flutter_apple_plugin_library`"),
    "linux": ([FlutterLinuxPluginInfo], "a `flutter_linux_plugin_library`"),
    "macos": ([CcInfo, FlutterSwiftPMAppLibraryInfo], "a `flutter_apple_plugin_library`"),
    "windows": ([FlutterWindowsPluginInfo], "a `flutter_windows_plugin_library`"),
}

def _check(ctx):
    a = ctx.attr
    p = a.platform
    if not (a.plugin_class or a.dart_plugin_class or a.ffi_plugin or a.default_package):
        fail("%s: a plugin platform has a `plugin_class`, a `dart_plugin_class`, `ffi_plugin` or a `default_package`, as flutter_tools requires of one." % ctx.label)
    if a.dart_file_name and not a.dart_plugin_class:
        fail("%s: `dart_file_name` names the file of the `dart_plugin_class`, which is not set." % ctx.label)
    if p == "web" and (a.dart_file_name or a.ffi_plugin):
        fail("%s: a web plugin platform has a `plugin_class` and its `file_name`, not `dart_file_name` or `ffi_plugin`." % ctx.label)
    if a.file_name and p != "web":
        fail("%s: `file_name` is a web plugin's; on %s, `dart_file_name` names the file of the `dart_plugin_class`." % (ctx.label, p))
    if a.package and p != "android":
        fail("%s: `package` is the Java package of an Android `plugin_class`; this platform is %s." % (ctx.label, p))
    if a.group and p != "android":
        fail("%s: `group` is the Maven group of an Android plugin's AAR; this platform is %s." % (ctx.label, p))
    if p == "android" and a.plugin_class and a.plugin_class != "none" and not a.package:
        fail("%s: an Android `plugin_class` needs its Java `package`." % ctx.label)
    annotated = getattr(a, "annotated_package", "")
    android_lib = getattr(a, "android_lib", None)
    if android_lib != None and JavaInfo not in android_lib:
        fail("%s names %s, which is not an Android library: use a `flutter_android_plugin_library`, or any target with JavaInfo." % (_annotation(annotated, p), android_lib.label))
    lib = a.apple_lib or a.lib
    if lib == None:
        return
    providers, what = _LIB_PROVIDERS[p]
    if not (FlutterUnbuiltNativeCodeInfo in lib or [x for x in providers if x in lib]):
        if annotated:
            fail("%s names %s, which is not a %s plugin library: use %s." % (_annotation(annotated, p), lib.label, PLATFORM_NAMES[p], what))
        fail("%s: `lib` %s is not a %s library: use %s." % (ctx.label, lib.label, p, what))
    if annotated and p in ("ios", "macos"):
        _check_annotated_module(lib, annotated, p, a.plugin_class)

def _annotation(package, platform):
    return "`flutter_pub.annotation(package = \"%s\", %s_library = ...)`" % (package, platform)

def _modules_found(lib, package, plugin_class):
    """The modules of an Apple library that is not the one the registrant imports, or None when it is.

    The registrant imports a plugin's module by the package's name (`import
    <package>`, `@import <package>;`) when its platform has a `plugin_class`.
    A library of another module would fail the registrant's compile, far
    from the target that names it.

    Args:
        lib: The library's target.
        package: The plugin's package name.
        plugin_class: The platform's `plugin_class`.

    Returns:
        None when nothing is wrong, or a description of the library's
        modules.
    """
    if not plugin_class or plugin_class == "none" or FlutterSwiftPMAppLibraryInfo in lib or FlutterUnbuiltNativeCodeInfo in lib:
        return None
    modules = sorted([m.name for m in lib[SwiftInfo].direct_modules]) if SwiftInfo in lib else []
    if package in modules:
        return None
    return " and ".join(["`%s`" % m for m in modules]) if modules else "not one Swift can import"

def _check_annotated_module(lib, package, platform, plugin_class):
    """Fails unless an annotated Apple library is the module the plugin registrant imports."""
    found = _modules_found(lib, package, plugin_class)
    if found == None:
        return
    fail((
        "{annotation} names {label}, whose module is {found}, and the plugin registrant imports " +
        "`{package}`, the module of {package}'s `{cls}`. Give the library `module_name = \"{package}\"`."
    ).format(
        annotation = _annotation(package, platform),
        label = lib.label,
        found = found,
        package = package,
        cls = plugin_class,
    ))

def check_registrant_modules(label, package, targets):
    """Fails unless each Apple library of a plugin's platforms is the module the registrant imports.

    A `flutter_plugin_platform` does not know the package it belongs to, so
    the plugin checks the libraries of its `platforms`, where the registrant's
    import (named after the package) is known.

    Args:
        label: The plugin's label, for the failure message.
        package: The plugin's package name.
        targets: Its `platforms`, each a `flutter_plugin_platform`.
    """
    for target in targets:
        info = target[FlutterPluginPlatformInfo]
        if info.platform not in ("ios", "macos") or info.lib == None:
            continue
        found = _modules_found(info.lib, package, info.plugin_class)
        if found != None:
            fail((
                "{label}: {target}, its {platform} platform, takes {lib}, whose module is {found}, " +
                "and the plugin registrant imports `{package}`, the module of {package}'s `{cls}`. " +
                "Give the library `module_name = \"{package}\"`."
            ).format(
                label = label,
                target = target.label,
                platform = PLATFORM_NAMES[info.platform],
                lib = info.lib.label,
                found = found,
                package = package,
                cls = info.plugin_class,
            ))

def _flutter_plugin_platform_impl(ctx):
    _check(ctx)
    a = ctx.attr
    return [FlutterPluginPlatformInfo(
        platform = a.platform,
        plugin_class = a.plugin_class,
        dart_plugin_class = a.dart_plugin_class,
        dart_file_name = a.dart_file_name,
        file_name = a.file_name,
        ffi_plugin = a.ffi_plugin,
        default_package = a.default_package,
        package = a.package,
        group = a.group,
        lib = a.apple_lib or a.lib,
    )]

_ATTRS = {
    "platform": attr.string(
        doc = "The platform: the entry's key under `platforms:`.",
        mandatory = True,
        values = PLUGIN_PLATFORMS,
    ),
    "plugin_class": attr.string(
        doc = "`pluginClass`: the class registered with the platform's plugin registry. On web, the Dart class whose `registerWith(Registrar)` the web registrant calls.",
    ),
    "dart_plugin_class": attr.string(
        doc = "`dartPluginClass`: the Dart class whose `registerWith()` the Dart plugin registrant calls before `main()`.",
    ),
    "dart_file_name": attr.string(
        doc = "`dartFileName`: the library under `lib/` that declares `dart_plugin_class`. Defaults to `<package>.dart`.",
    ),
    "file_name": attr.string(
        doc = "`fileName`: the library under `lib/` that declares a web `plugin_class`. Defaults to `<package>.dart`.",
    ),
    "ffi_plugin": attr.bool(
        doc = "`ffiPlugin`: the platform's native code is a library that Dart opens through `dart:ffi`, not a registered class.",
    ),
    "default_package": attr.string(
        doc = "`default_package`: for a federated plugin, the package that implements it on this platform.",
    ),
    "package": attr.string(
        doc = "`package`: the Java package of an Android `plugin_class`.",
    ),
    "group": attr.string(
        doc = "Android only: the Maven group `flutter_android_aar` publishes the plugin's AAR under (Gradle's `group`, which a plugin's `android/build.gradle` sets). A workspace plugin built into an AAR must set it; there is no default, as a wrong group would publish under someone else's coordinates.",
    ),
}

def _lib_attrs(providers):
    """`lib` and `apple_lib`, each requiring its providers when `providers` is True."""
    return {
        "lib": attr.label(
            doc = "The platform's native library on Linux and Windows. `flutter_plugin_platform` selects it on the platform.",
            providers = [[FlutterLinuxPluginInfo], [FlutterWindowsPluginInfo], [FlutterUnbuiltNativeCodeInfo]] if providers else [],
        ),
        "apple_lib": attr.label(
            doc = "The platform's native library on iOS and macOS, as `lib` is on the others. A separate attribute for its aspects, which need an Apple build.",
            providers = [[CcInfo], [FlutterSwiftPMAppLibraryInfo], [FlutterUnbuiltNativeCodeInfo]] if providers else [],
            # The libraries' resources, as an app's bundling collects them from
            # its own dependencies: the runner links the libraries through the
            # aggregator, which carries them on (`flutter_apple_plugins_aggregator`).
            # The public headers of a C-family module, for its add-to-app
            # framework. And an Objective-C library's Clang module as Swift
            # sees it, for the registrant's `import`.
            aspects = [apple_resource_aspect, module_headers_aspect, swift_clang_module_aspect],
        ),
    }

flutter_plugin_platform_rule = rule(
    implementation = _flutter_plugin_platform_impl,
    attrs = dict(_ATTRS, **_lib_attrs(providers = True)),
    doc = "The rule of `flutter_plugin_platform`, whose `lib` is analysed in every build it is reached in.",
)

# The `flutter_plugin_platform` of a generated plugin whose library on the
# platform is the one the root's `flutter_pub.annotation` names. `_check`
# checks that library, with a message naming the annotation rather than
# Bazel's own for a missing provider, and checks an Apple one's module.
_flutter_annotated_plugin_platform_rule = rule(
    implementation = _flutter_plugin_platform_impl,
    attrs = dict(
        _ATTRS,
        annotated_package = attr.string(
            doc = "The package whose `flutter_pub.annotation(<platform>_library = ...)` names `lib`.",
            mandatory = True,
        ),
        android_lib = attr.label(
            doc = "Android only: the library the annotation names, which the plugin's " +
                  "`exports` lists, checked here so that a wrong one fails naming the annotation.",
        ),
        **_lib_attrs(providers = False)
    ),
    doc = "`flutter_plugin_platform` of a generated plugin whose library the root's `flutter_pub.annotation` replaces.",
)

def flutter_plugin_platform(name, platform, lib = None, **kwargs):
    """A plugin's registration and native library for one platform.

    Args:
        name: Target name.
        platform: `android`, `ios`, `linux`, `macos`, `web` or `windows`.
        lib: The platform's native library: a `flutter_apple_plugin_library`
            on iOS and macOS, a `flutter_linux_plugin_library` or
            `flutter_windows_plugin_library` on the desktops. Only a build for
            `platform` analyses it, so two platforms' libraries with one
            module name never meet, and one library may serve iOS and macOS
            both. An Android plugin's library is its `flutter_plugin`'s
            `exports`.
        **kwargs: `plugin_class`, `dart_plugin_class`, `dart_file_name`,
            `file_name`, `ffi_plugin`, `default_package`, `package`, `group`, and the
            common attributes. See the rule.
    """
    _plugin_platform(flutter_plugin_platform_rule, name, platform, lib, **kwargs)

def flutter_annotated_plugin_platform(name, platform, lib, annotated_package, **kwargs):
    """`flutter_plugin_platform` of a generated plugin whose `lib` the root's annotation names.

    Args:
        name: Target name.
        platform: `android`, `ios`, `linux`, `macos` or `windows`.
        lib: The library `flutter_pub.annotation(<platform>_library = ...)` names.
            On Android, the plugin's `exports` is what links it, and it is only
            checked here.
        annotated_package: The annotated package.
        **kwargs: As `flutter_plugin_platform`'s.
    """
    if platform == "android":
        _flutter_annotated_plugin_platform_rule(
            name = name,
            platform = platform,
            android_lib = select({
                Label("@platforms//os:android"): lib,
                "//conditions:default": None,
            }),
            annotated_package = annotated_package,
            **kwargs
        )
        return
    _plugin_platform(_flutter_annotated_plugin_platform_rule, name, platform, lib, annotated_package = annotated_package, **kwargs)

def _plugin_platform(rule_kind, name, platform, lib, **kwargs):
    if lib != None:
        if platform not in _LIB_PROVIDERS:
            fail("flutter_plugin_platform %s: a %s plugin platform has no `lib`.%s" % (
                name,
                platform,
                " Its Kotlin or Java is the `flutter_plugin`'s `exports`, which rules_android's dexing follows." if platform == "android" else "",
            ))
        lib = select({
            Label("@platforms//os:" + platform): lib,
            "//conditions:default": None,
        })
    if platform in ("ios", "macos"):
        rule_kind(name = name, platform = platform, apple_lib = lib, **kwargs)
    else:
        rule_kind(name = name, platform = platform, lib = lib, **kwargs)

def plugin_platforms_of(label, targets):
    """The `FlutterPluginPlatformInfo` of each of a plugin's `platforms`, by platform.

    Args:
        label: The plugin's label, for the failure message.
        targets: Its `platforms`.

    Returns:
        A dict of platform to `FlutterPluginPlatformInfo`.
    """
    by_platform = {}
    for target in targets:
        info = target[FlutterPluginPlatformInfo]
        if info.platform in by_platform:
            fail("%s: `platforms` has two %s entries, %s and the one before it." % (label, info.platform, target.label))
        by_platform[info.platform] = info
    return by_platform

def apple_resource_info(lib):
    """The resources an Apple plugin library carries, or None."""
    return lib[AppleResourceInfo] if AppleResourceInfo in lib else None
