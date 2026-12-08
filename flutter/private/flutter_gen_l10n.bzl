"""`flutter_gen_l10n`: ARB files in, generated `AppLocalizations` Dart out.

Runs the gen-l10n generator vendored by `flutter_gen_l10n_repo`. Configuration
comes from rule attributes rather than an `l10n.yaml`, because Bazel must know
the output file names during analysis and a file read at action time cannot
inform that. An `l10n.yaml` in the workspace is simply not consulted.

## Why the outputs are grouped, not one-per-input

The generator emits one Dart file per **primary language subtag**, not per arb
file. `app_es.arb` and `app_es_419.arb` together produce a single
`app_localizations_es.dart` holding both `AppLocalizationsEs` and
`AppLocalizationsEs419`. Declaring one output per input would therefore promise
Bazel files the generator never writes, and the build would fail with an opaque
"output was not created" the first time anyone added a regional variant. The
grouping below is what keeps that correct.
"""

load("@rules_dart//dart:utils.bzl", "PATH_MAPPING", "non_dart_transition")
load("//flutter/private:exec_groups.bzl", "PORTABLE", "PORTABLE_EXEC_GROUPS")
load("//flutter/private:path_mapping.bzl", "dirname")

visibility("//flutter/...")

def _locale_of(basename, prefix, label):
    """The locale a template-prefixed arb filename encodes, e.g. `es_419`."""
    if not basename.endswith(".arb"):
        fail("%s: `arbs` must be .arb files, got %r." % (label, basename))
    if not basename.startswith(prefix):
        fail(
            ("%s: arb file %r does not start with %r, the prefix implied by " +
             "template_arb_file. gen-l10n identifies a file's locale by the " +
             "part of its name after that prefix, so every arb must share " +
             "it.") % (label, basename, prefix),
        )
    return basename[len(prefix):-len(".arb")]

def _primary_subtag(locale):
    """`es_419` and `zh_Hant_TW` collapse to `es` and `zh`."""
    for sep in ["_", "-"]:
        if sep in locale:
            return locale.split(sep)[0]
    return locale

def _output_names(ctx, prefix):
    """Declared output filenames: the base file plus one per primary subtag."""
    base = ctx.attr.output_localization_file
    if not base.endswith(".dart"):
        fail("%s: output_localization_file must end in .dart, got %r." % (
            ctx.label,
            base,
        ))
    stem = base[:-len(".dart")]

    subtags = []
    for src in ctx.files.arbs:
        subtag = _primary_subtag(_locale_of(src.basename, prefix, ctx.label))
        if subtag not in subtags:
            subtags.append(subtag)

    # Sorted so the declared set does not depend on `arbs` ordering.
    return [base] + ["%s_%s.dart" % (stem, s) for s in sorted(subtags)]

def _flutter_gen_l10n_impl(ctx):
    template = ctx.attr.template_arb_file
    underscore = template.rfind("_")
    if underscore < 0 or not template.endswith(".arb"):
        fail(
            ("%s: template_arb_file must look like `<prefix>_<locale>.arb` " +
             "(e.g. `app_en.arb`), got %r.") % (ctx.label, template),
        )
    prefix = template[:underscore + 1]

    srcs = ctx.files.arbs
    if not srcs:
        fail("%s: `arbs` must not be empty." % ctx.label)

    templates = [s for s in srcs if s.basename == template]
    if not templates:
        fail(
            "%s: template_arb_file %r is not among `arbs`. The template " %
            (ctx.label, template) +
            "carries the messages every other locale is checked against, so " +
            "it must be one of the inputs.",
        )

    # Outputs land together, beside the arb files unless `output_dir` says
    # otherwise: the generated files import each other by bare filename, so
    # they have to be siblings.
    arb_dir = srcs[0].dirname
    for s in srcs:
        if s.dirname != arb_dir:
            fail(
                ("%s: every arb must sit in one directory (gen-l10n takes a " +
                 "single --arb-dir); %r is in %r but %r is in %r.") % (
                    ctx.label,
                    srcs[0].basename,
                    arb_dir,
                    s.basename,
                    s.dirname,
                ),
            )

    rel_dir = srcs[0].short_path[:-len(srcs[0].basename)]
    if rel_dir.startswith(ctx.label.package + "/"):
        rel_dir = rel_dir[len(ctx.label.package) + 1:]
    output_dir = ctx.attr.output_dir
    if output_dir:
        # One spelling per directory: an empty, `.` or `..` part would name
        # it another way (`./x`, `a//b`, `x/`) or leave the package (`/x`,
        # `../x`).
        if [part for part in output_dir.split("/") if part in ("", ".", "..")]:
            fail(
                ("%s: output_dir must be a directory of the package, relative " +
                 "to it, got %r.") % (ctx.label, output_dir),
            )
        rel_dir = output_dir + "/"

    outs = [
        ctx.actions.declare_file(rel_dir + name)
        for name in _output_names(ctx, prefix)
    ]

    # The entrypoint parses `--key=value`, so each flag is one argv entry. The
    # two directories reach it as Files, so they are path-mapped.
    args = ctx.actions.args()
    args.add("--project-dir=.")
    args.add_all([srcs[0]], map_each = dirname, format_each = "--arb-dir=%s")
    args.add_all([outs[0]], map_each = dirname, format_each = "--output-dir=%s")
    argv = [
        "--template-arb-file=" + template,
        "--output-localization-file=" + ctx.attr.output_localization_file,
        "--output-class=" + ctx.attr.output_class,
        "--localizations-package=" + ctx.attr.localizations_package,
    ]
    if ctx.attr.preferred_supported_locales:
        argv.append("--preferred-supported-locales=" +
                    ",".join(ctx.attr.preferred_supported_locales))
    if ctx.attr.header:
        argv.append("--header=" + ctx.attr.header)
    if ctx.attr.use_deferred_loading:
        argv.append("--use-deferred-loading")
    if not ctx.attr.nullable_getter:
        argv.append("--no-nullable-getter")
    if ctx.attr.required_resource_attributes:
        argv.append("--required-resource-attributes")
    if ctx.attr.use_escaping:
        argv.append("--use-escaping")
    if ctx.attr.relax_syntax:
        argv.append("--relax-syntax")
    if ctx.attr.use_named_parameters:
        argv.append("--use-named-parameters")
    if ctx.attr.suppress_warnings:
        argv.append("--suppress-warnings")
    args.add_all(argv)

    ctx.actions.run(
        executable = ctx.executable._generator,
        arguments = [args],
        inputs = srcs,
        outputs = outs,
        mnemonic = "FlutterGenL10n",
        exec_group = PORTABLE,
        execution_requirements = PATH_MAPPING,
        progress_message = "Generating localizations for %{label}",
    )

    return [DefaultInfo(files = depset(outs))]

flutter_gen_l10n = rule(
    implementation = _flutter_gen_l10n_impl,
    # Generated code does not vary by web compiler or creation tracking: one
    # generation, shared by every copy of the library that lists it in `srcs`,
    # which compiles it in its own configuration.
    cfg = non_dart_transition,
    attrs = {
        "arbs": attr.label_list(
            doc = "The `.arb` files, all in one directory, including the " +
                  "template. Their names determine the generated file names.",
            allow_files = [".arb"],
            mandatory = True,
        ),
        "template_arb_file": attr.string(
            doc = "The arb holding the source-of-truth messages. Its name " +
                  "also fixes the `<prefix>_` every other arb must share.",
            default = "app_en.arb",
        ),
        "output_localization_file": attr.string(
            doc = "Base output file name; per-locale files append the " +
                  "primary language subtag to its stem.",
            default = "app_localizations.dart",
        ),
        "output_dir": attr.string(
            doc = "Directory the generated files are written to, as " +
                  "`l10n.yaml`'s `output-dir`. It is relative to the package, " +
                  "which plays the part of the project directory " +
                  "`flutter gen-l10n` resolves it against, and is written " +
                  "as a plain relative path such as `lib/gen_l10n`: no " +
                  "leading or trailing `/`, `.` or `..`. Empty writes them " +
                  "beside the arb files.",
        ),
        "output_class": attr.string(
            doc = "Name of the generated abstract class.",
            default = "AppLocalizations",
        ),
        "localizations_package": attr.string(
            doc = "The package the generated file imports the framework's " +
                  "localizations from, and whose delegates follow its own in " +
                  "`localizationsDelegates`: `flutter_localizations`, or a " +
                  "standalone UI package, `material_ui` or `cupertino_ui`, " +
                  "which `flutter gen-l10n` chooses from the package's " +
                  "dependencies. `none` imports none, and the list holds " +
                  "only the generated delegate, for an app that lists the " +
                  "others itself. Values other than `flutter_localizations` " +
                  "need Flutter 3.50.2 or later.",
            default = "flutter_localizations",
            values = ["flutter_localizations", "material_ui", "cupertino_ui", "none"],
        ),
        "preferred_supported_locales": attr.string_list(
            doc = "Locales to place first in `supportedLocales`.",
        ),
        "header": attr.string(
            doc = "Comment text prepended to every generated file.",
        ),
        "use_deferred_loading": attr.bool(
            doc = "Emit deferred imports, for web code splitting.",
            default = False,
        ),
        "nullable_getter": attr.bool(
            doc = "Whether `AppLocalizations.of(context)` may return null. " +
                  "Upstream's default is True.",
            default = True,
        ),
        "required_resource_attributes": attr.bool(
            doc = "Require `@`-metadata for every message.",
            default = False,
        ),
        "use_escaping": attr.bool(
            doc = "Honour single-quote escaping in ICU messages.",
            default = False,
        ),
        "relax_syntax": attr.bool(
            doc = "Accept upstream's relaxed ICU syntax.",
            default = False,
        ),
        "use_named_parameters": attr.bool(
            doc = "Generate named rather than positional parameters.",
            default = False,
        ),
        "suppress_warnings": attr.bool(
            doc = "Silence generator warnings, including untranslated " +
                  "message reports. Off by default deliberately.",
            default = False,
        ),
        "_generator": attr.label(
            default = "//flutter/private/gen_l10n:gen_l10n",
            executable = True,
            cfg = config.exec(PORTABLE),
        ),
    },
    exec_groups = PORTABLE_EXEC_GROUPS,
    doc = "Generates Flutter `AppLocalizations` Dart from `.arb` files.",
)
