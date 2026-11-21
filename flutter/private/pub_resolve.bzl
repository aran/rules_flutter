"""Saying how each `path` package of a lock is built, or that it is not.

`flutter_pub.from_lock(resolve = {name: label})` names, for a package of the
lock, the target that builds it. Every `path` entry of the lock must be named in
exactly one of three attributes: `resolve`, the target that builds it;
`build_from_pubspec`, to build its directory from its pubspec as a hosted
package is built; or `ignored`, with the reason no Bazel build may contain it.
A hosted, git or sdk entry may be mapped too, to replace the locked
package for the whole graph with a fork or a patched copy: the hub's label for
the package is the target, so a hosted package that depends on it gets it, and
the locked package is not fetched.

Where a `path` entry points is pub's concern only: the map already says where
Bazel gets the package, which may be another module (a sibling checkout pub
reads by path and Bazel takes from a `bazel_dep`). What holds the mapping to the
lock is that the target declares the package's name, checked at analysis
(`resolved_package.bzl`).

How each tag names its lock's packages is checked by rules_dart's
`pub_lock_mapping_error`, as `pub.from_lock` checks its own, when the
extension reads the lock, so a wrong map fails every Bazel command that loads
the module, naming the lock, the package and the fix. What is here is how the
maps of every tag combine. Every function returns messages and never calls
`fail`: a unit test cannot catch `fail`.
"""

load("@rules_dart//dart/pub:pub_lock_package.bzl", "published_by_rules_dart")

visibility("//flutter/...")

def lock_directory(lock):
    """The directory of a lock, from the root of its repository.

    The lock's Bazel package, and below it whatever directory the label's
    name reaches (`//app:lock/pubspec.lock` is in `app/lock`).

    Args:
        lock: The lock's `Label`.

    Returns:
        The directory, `/`-separated; empty for the repository root.
    """
    parts = [p for p in [lock.package, lock.name.rpartition("/")[0]] if p]
    return "/".join(parts)

def root_decided(locks):
    """The packages the root module's locks list from a source with no version order.

    Only a hosted package has a version order, so only its entries can be
    weighed against each other across modules (the highest wins). A `git`,
    `sdk` or `path` package the root's lock lists is the build's as the root
    says, over another module's entry for it and over how that module's tag
    maps it, as a root `git_override` is over a `bazel_dep`. rules_dart's
    `pub` decides the same way. Its `sdk` rule is narrower: the root decides an
    `sdk` entry only when the rule set supplies that package itself, or a
    dependency's `resolve` would be cancelled with nothing left to build the
    package. Every `sdk` entry here is a Flutter SDK package rules_flutter
    supplies (`lock_entry_kind`), so all of them qualify.

    Args:
        locks: One `struct(module, tag, packages)` per tag, `module` having
            `is_root`.

    Returns:
        A dict of package name to its `source` in the first root lock listing it.
    """
    found = {}
    for lock in locks:
        if lock.module.is_root:
            for name, info in lock.packages.items():
                if info.get("source") in ("git", "sdk", "path"):
                    found.setdefault(name, info.get("source"))
    return found

def counting(lock, decided):
    """What counts of a tag: without another module's word on a package the root decides.

    Args:
        lock: A `struct(module, tag, packages, flutter_constraint)`, as the
            extension reads each tag.
        decided: `root_decided`'s packages.

    Returns:
        `lock` with the same fields, and `dropped`: the names it lists that
        do not count. Its `tag` has only `name`, `lock`, `resolve`,
        `build_from_pubspec` and `ignored` when any do not.
    """
    dropped = [] if lock.module.is_root else sorted([n for n in lock.packages if n in decided])
    if not dropped:
        return struct(module = lock.module, tag = lock.tag, packages = lock.packages, flutter_constraint = lock.flutter_constraint, dropped = [])
    tag = lock.tag
    return struct(
        module = lock.module,
        tag = struct(
            name = tag.name,
            lock = tag.lock,
            resolve = {n: t for n, t in tag.resolve.items() if n not in decided},
            build_from_pubspec = [n for n in tag.build_from_pubspec if n not in decided],
            ignored = {n: r for n, r in tag.ignored.items() if n not in decided},
        ),
        packages = {n: info for n, info in lock.packages.items() if n not in decided},
        flutter_constraint = lock.flutter_constraint,
        dropped = dropped,
    )

def _where(lock):
    """The tag of a lock, for messages: its label within its module, and the module unless it is the root."""
    label = lock.tag.lock
    where = "the flutter_pub.from_lock() for //{}:{} (hub \"{}\"".format(label.package, label.name, lock.tag.name)
    if not lock.module.is_root:
        where += ", in module `{}`".format(lock.module.name)
    return where + ")"

def _choose(name, locks, root_advice):
    """How to settle a disagreement over a package, which only the root can when another module's lock is in it."""
    if not [lock for lock in locks if not lock.module.is_root]:
        return root_advice
    return (
        "The root module's lock decides a `path`, `git` or `sdk` package it lists, over every other " +
        "module's lock: list \"{}\" in a lock of the root module (as a `path` dependency override, " +
        "say) and say there how it is built."
    ).format(name)

def resolved_targets(locks):
    """The packages mapped to workspace targets, over every `flutter_pub.from_lock()` tag.

    A mapped package is that target for the whole build: there is one
    repository per package, however many locks list it. The same package
    mapped to two different targets cannot be one repository.

    Args:
        locks: The tags that count (`counting`), each a `struct(module, tag)`:
            the module's `name` and `is_root`, and the tag's `name`, `lock`
            and `resolve` (package name to target `Label`).

    Returns:
        `struct(targets, errors)`: `targets`, a dict of package name to
        `struct(target, lock, hub, by)` for the first tag that mapped it, `by`
        being that tag's struct; `errors`, the messages, in a stable order.
    """
    mapped = {}
    for lock in locks:
        for name, target in lock.tag.resolve.items():
            mapped.setdefault(name, []).append(struct(target = str(target), lock = str(lock.tag.lock), hub = lock.tag.name, by = lock))
    targets = {}
    errors = []
    for name in sorted(mapped.keys()):
        mappings = mapped[name]
        targets[name] = mappings[0]
        if len({x.target: True for x in mappings}) > 1:
            errors.append((
                "Package \"{name}\" is mapped to different targets:\n" +
                "{lines}\n" +
                "rules_flutter builds one copy of each package. {choose}"
            ).format(
                name = name,
                lines = "\n".join([
                    "  - {} (by the `resolve` of {})".format(x.target, _where(x.by))
                    for x in mappings
                ]),
                choose = _choose(name, [x.by for x in mappings], "Map it to one target."),
            ))
    return struct(targets = targets, errors = errors)

def mapping_conflicts(locks, targets):
    """The packages one tag maps with `resolve` and another builds from its pubspec or ignores.

    A mapped package is the target for the whole build, so it cannot also be
    the directory another lock builds or the package another lock ignores.
    Saying so, rather than taking the target, is what rules_dart's `pub` does.
    One tag naming a package twice is `pub_lock_mapping_error`'s to refuse.

    Only the tags that count are compared (`counting`): a package the root's
    lock lists from `path`, `git` or `sdk` is the root's to map, and another
    module's word on it is dropped, not refused. What is left involving
    another module's lock the root settles by listing the package itself.

    Args:
        locks: The tags that count, each a `struct(module, tag)` as
            `resolved_targets` takes them, the tag also having
            `build_from_pubspec` and `ignored`.
        targets: `resolved_targets`'s targets: the packages a tag maps.

    Returns:
        The messages, by package name and then by the order of `locks`.
    """
    found = []
    for lock in locks:
        for attr_name, names in (("build_from_pubspec", lock.tag.build_from_pubspec), ("ignored", lock.tag.ignored.keys())):
            for name in names:
                if name in targets:
                    found.append((name, attr_name, lock))
    return [
        (
            "Package \"{name}\" is mapped to {target} by the `resolve` of {resolver} and named by " +
            "`{attr}` in {namer}. rules_flutter builds one copy of each package. {choose}"
        ).format(
            name = name,
            target = targets[name].target,
            resolver = _where(targets[name].by),
            attr = attr_name,
            namer = _where(lock),
            choose = _choose(name, [targets[name].by, lock], "Map it with `resolve` in every lock that names it, or in none."),
        )
        for name, attr_name, lock in sorted(found, key = lambda f: f[0])
    ]

def published_here_targets(locks, targets):
    """The packages rules_dart publishes to pub.dev, mapped to its own targets.

    `runfiles` reaches a build two ways: as `@rules_dart//dart/runfiles`, and
    from pub.dev, where each rules_dart release publishes those sources. Those
    are one package, so a build holds one copy, the one that came with the
    rules: it knows the runfiles layout of the rules_dart building it, whichever
    release a lock resolved. It is a `resolve` stated by the package's
    publisher, as rules_dart's own `pub` extension states it, so the two
    extensions serve the package alike. A lock's version of it is not compared,
    as with any `resolve`; code the rules' copy does not fit fails to compile.

    Only pub.dev's package is this one. A `runfiles` that any lock takes from
    another registry, git or a path is some other package of that name, and so
    is the build's to place. A `resolve` of it by any tag wins.

    Args:
        locks: One `struct(lock, hub, packages)` per tag: the lock's `Label`,
            the hub's name, and the lock's packages as `parse_pubspec_lock`
            returns them.
        targets: `resolved_targets`'s targets: the packages a tag maps.

    Returns:
        A dict of package name to `struct(target, lock, hub)`, as
        `resolved_targets` gives, for each published package some lock lists
        from pub.dev alone and no tag maps.
    """
    result = {}
    for name, target in published_by_rules_dart([lock.packages for lock in locks]).items():
        if name in targets:
            continue
        listed = [lock for lock in locks if name in lock.packages]
        result[name] = struct(target = str(target), lock = str(listed[0].lock), hub = listed[0].hub)
    return result
