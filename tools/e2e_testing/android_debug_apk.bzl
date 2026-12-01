"""An Android APK built in debug, with or without compressing its Dart program.

A test of what a `-c dbg` APK stores reads the APK as `data`, built in debug
whatever flags the test is run with. Two such APKs of one app differ only in
`--@rules_flutter//flutter:compress_android_debug_program`, so each is copied
under the name of its target: their runfiles paths would otherwise be one.
"""

_COMPILATION_MODE = "//command_line_option:compilation_mode"
_COMPRESS = str(Label("//flutter:compress_android_debug_program"))

def _transition_impl(_settings, attr):
    return {
        _COMPILATION_MODE: "dbg",
        _COMPRESS: attr.compress,
    }

_transition = transition(
    implementation = _transition_impl,
    inputs = [],
    outputs = [_COMPILATION_MODE, _COMPRESS],
)

def _impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".apk")
    ctx.actions.symlink(output = out, target_file = ctx.file.apk)
    return [DefaultInfo(files = depset([out]), runfiles = ctx.runfiles([out]))]

android_debug_apk = rule(
    implementation = _impl,
    doc = "The APK `apk`, built with `-c dbg`, as `<name>.apk`.",
    attrs = {
        "apk": attr.label(
            allow_single_file = [".apk"],
            cfg = _transition,
            mandatory = True,
            doc = "The APK of a `flutter_android_app`, such as `:app.apk`.",
        ),
        "compress": attr.bool(
            doc = "Sets `--@rules_flutter//flutter:compress_android_debug_program`.",
        ),
    },
)
