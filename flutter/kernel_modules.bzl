"""The aspect that compiles Flutter libraries to kernel modules, for rules of your own.

A rule that builds a program from Flutter libraries attaches
`flutter_module_aspect` to its `deps`, and an aspect names it in `requires`:

    load("@rules_flutter//flutter:kernel_modules.bzl", "flutter_module_aspect")

    my_flutter_test = rule(
        attrs = {
            "deps": attr.label_list(aspects = [flutter_module_aspect]),
        },
        ...
    )

Every library below then has a `DartModuleInfo`
(`@rules_dart//dart:providers.bzl`). A `flutter_test` over the same library in
the same configuration compiles it with the same actions. rules_dart's README,
"Linking programs from modules", says how to make a program of the modules, and
what to do when `--@rules_dart//dart:modular_kernel` is off and there are none.

The modules are compiled for debug mode, which is what a test runs in, whatever
the compilation mode of the build; they cannot be linked into a profile or
release program. They need a Flutter toolchain for the platform the build runs
on.

`DartModuleInfo` is the interface. The actions that make it, their mnemonics and
arguments, and how a library is split into modules may change in any release.
"""

load("//flutter/private:flutter_module.bzl", _flutter_module_aspect = "flutter_module_aspect")

flutter_module_aspect = _flutter_module_aspect
