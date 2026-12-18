"""Unit tests of the repository a hosted, git or Flutter SDK package's member is made in.

Bazel's repository contents cache takes a repository whose rule returns
`reproducible = True`, and not one that links out of itself.
`flutter_pub_package`'s implementation runs here, over a plugin whose files
root is a subdirectory of its repository, against a context with only the calls
such a member makes and no `symlink`: any other call, a link included, stops
the test's analysis with "'struct' value has no field or method".
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")

# buildifier: disable=bzl-visibility
load("//flutter/private:flutter_pub_package.bzl", "flutter_pub_package_impl")

_FILES = Label("@@+r+files//packages/p:BUILD.bazel")
_PREFIX = "@@+r+files//packages/p:"
_FETCHED = {
    "source": "hosted",
    "package_name": "p",
    "version": "1.0.0",
    "sha256": "0" * 64,
    "base_url": "https://pub.dev",
}

def _pubspec(fields):
    return {"ok": {
        "name": "p",
        "dependencies": [],
        "sdk": "^3.4.0",
        "language_version": "3.4",
        "flutter": None,
        "flutter_minimum": None,
        "constraints": {},
        "unsatisfied": {},
        "fields": fields,
    }}

def _fake_path(files, rel):
    """A `path` in a tree of `files` (path to content), as a repository rule sees it."""
    prefix = rel + "/" if rel else ""
    is_file = rel in files
    is_dir = not is_file and bool([f for f in files if f.startswith(prefix)])

    def get_child(name):
        return _fake_path(files, prefix + name)

    def readdir(watch = "auto"):  # buildifier: disable=unused-variable
        names = {f[len(prefix):].split("/")[0]: True for f in files if f.startswith(prefix)}
        return [_fake_path(files, prefix + n) for n in sorted(names.keys())]

    return struct(
        rel = rel,
        exists = is_file or is_dir,
        is_dir = is_dir,
        basename = rel.split("/")[-1],
        get_child = get_child,
        readdir = readdir,
    )

def _member(files, fields):
    """Runs `flutter_pub_package`'s implementation over `files`; returns what it did."""
    written = {}
    watched_trees = []
    root = _fake_path(files, "")

    def path(target):
        if target == _FILES:
            return struct(dirname = root)
        return struct(exists = False)

    def read(target, watch = "auto"):  # buildifier: disable=unused-variable
        if target.rel == "pub_files.bzl":
            return "FILES = " + json.encode(_FETCHED) + "\n"
        return files[target.rel]

    ctx = struct(
        attr = struct(
            unusable = "",
            framework_json = None,
            lock = None,
            files = _FILES,
            package_name = "p",
            version = "",
            sdks = [],
            prefix = "flutter_pub",
            index = None,
            overlay_roots = [],
            libraries = {},
            build_config_fields = {},
            android_deps = [],
            code_assets = [],
            ignore_hook = False,
        ),
        name = "flutter_pub__p",
        original_name = "flutter_pub__p",
        os = struct(name = "Linux", arch = "amd64"),
        path = path,
        read = read,
        watch = lambda _path: None,
        watch_tree = watched_trees.append,
        file = lambda name, content = "": written.update({name: content}),
        execute = lambda _args, **_kwargs: struct(return_code = 0, stdout = json.encode(_pubspec(fields)), stderr = ""),
        repo_metadata = lambda reproducible: struct(reproducible = reproducible),
    )
    return struct(
        metadata = flutter_pub_package_impl(ctx),
        written = written,
        watched_trees = watched_trees,
        root = root,
    )

_PLUGIN = {
    "pubspec.yaml": "",
    "LICENSE": "",
    "lib/p.dart": "",
    "assets/a.png": "",
    "shaders/s.frag": "",
    "shaders/common.glsl": "",
    "linux/CMakeLists.txt": "add_library(p SHARED p.cc)\n",
    "linux/p.cc": "",
    "linux/include/p/p.h": "",
    "linux/test/p_test.cc": "",
}

_PLUGIN_FIELDS = {"flutter": {
    "plugin": {"platforms": {"linux": {"pluginClass": "PPlugin"}}},
    "assets": ["assets/a.png"],
    "shaders": ["shaders/s.frag"],
}}

def _plugin_member_is_reproducible_test_impl(ctx):
    env = unittest.begin(ctx)
    made = _member(_PLUGIN, _PLUGIN_FIELDS)
    asserts.true(env, made.metadata.reproducible, "a member of a pinned files repository is cached")
    asserts.equals(env, [made.root], made.watched_trees)

    # It names every file where it is, in its files root, and globs none.
    build = made.written["BUILD.bazel"]
    for fragment in [
        '    srcs = ["%slib_srcs"],\n' % _PREFIX,
        '    root = "%sBUILD.bazel",\n' % _PREFIX,
        '    license_file = "%sLICENSE",\n' % _PREFIX,
        '        "%sassets/a.png",\n' % _PREFIX,
        '        "%sshaders/s.frag",\n' % _PREFIX,
        '    shader_includes = [\n        "%sshaders/common.glsl",\n        "%sshaders/s.frag",\n    ],\n' % (_PREFIX, _PREFIX),
        '    srcs = [\n        "%slinux/p.cc",\n    ],\n' % _PREFIX,
        '    hdrs = [\n        "%slinux/include/p/p.h",\n    ],\n' % _PREFIX,
    ]:
        asserts.true(env, fragment in build, "expected {} in:\n{}".format(repr(fragment), build))
    asserts.true(env, "glob(" not in build, build)
    asserts.true(env, "p_test.cc" not in build, "a plugin's tests are not its library:\n" + build)
    return unittest.end(env)

def _refused_member_is_not_cached_test_impl(ctx):
    env = unittest.begin(ctx)

    # A refusal may be this host's, with no Dart SDK to read the pubspec: it
    # is not the files' to say, so other hosts must not take it from the cache.
    written = {}
    files = {"pubspec.yaml": ""}
    root = _fake_path(files, "")
    ctx_ = struct(
        attr = struct(unusable = "", framework_json = None, lock = None, files = _FILES, package_name = "p", version = "", sdks = [], prefix = "flutter_pub", index = None),
        name = "flutter_pub__p",
        original_name = "flutter_pub__p",
        os = struct(name = "Linux", arch = "amd64"),
        path = lambda target: struct(dirname = root) if target == _FILES else struct(exists = False),
        read = lambda target, watch = "auto": "FILES = " + json.encode(_FETCHED) + "\n" if target.rel == "pub_files.bzl" else files[target.rel],
        watch = lambda _path: None,
        watch_tree = lambda _path: None,
        file = lambda name, content = "": written.update({name: content}),
        execute = lambda _args, **_kwargs: struct(return_code = 0, stdout = json.encode({"error": "no"}), stderr = ""),
        repo_metadata = lambda reproducible: struct(reproducible = reproducible),
    )
    asserts.false(env, flutter_pub_package_impl(ctx_).reproducible)
    return unittest.end(env)

def _listed_file_names_are_data_test_impl(ctx):
    env = unittest.begin(ctx)

    # A file the repository lists from the package's tree, not from its
    # pubspec, is named as a string literal: a quote in its name cannot end
    # the string and run as the BUILD file's code.
    injected = 'linux/inj"+fail("INJECTED")+".cc'
    made = _member(_PLUGIN | {injected: ""}, _PLUGIN_FIELDS)
    build = made.written["BUILD.bazel"]
    asserts.true(env, "        %s,\n" % repr(_PREFIX + injected) in build, build)
    asserts.true(env, 'fail("INJECTED")+"' not in build.replace(repr(_PREFIX + injected), ""), build)

    # One a label cannot carry fails the package's target, naming the package
    # and the file, and is never written as a label.
    made = _member(_PLUGIN | {"linux/a:b.cc": ""}, _PLUGIN_FIELDS)
    build = made.written["BUILD.bazel"]
    asserts.true(env, 'package p: its file \\"linux/a:b.cc\\" contains a colon' in build, build)
    asserts.true(env, "flutter_linux_plugin_library" not in build, build)
    return unittest.end(env)

_plugin_member_is_reproducible_test = unittest.make(_plugin_member_is_reproducible_test_impl)
_listed_file_names_are_data_test = unittest.make(_listed_file_names_are_data_test_impl)
_refused_member_is_not_cached_test = unittest.make(_refused_member_is_not_cached_test_impl)

def flutter_pub_member_repository_test_suite(name):
    unittest.suite(
        name,
        _plugin_member_is_reproducible_test,
        _listed_file_names_are_data_test,
        _refused_member_is_not_cached_test,
    )
