"""Who builds a `pubspec.lock` entry, decided by the entry's `source:`.

The lock's `source:` says where pub got the package. A hosted package is fetched
from its registry. An `sdk: flutter` package is Flutter's own, and pub writes
one for every `sdk: flutter` package the app's dependencies reach, not only the
ones the app names: `integration_test` brings `flutter_driver`, which brings
`fuchsia_remote_debug_protocol`. A list of package names would be wrong the day
a Flutter release adds one, so the only names this file knows are the two `sdk`
packages that are not built like the rest. A `path` package is the user's own:
the tag says how it is built (`resolve`, `build_from_pubspec`) or that it is
not (`ignored`). A `git`
package is fetched at the commit the lock records and built like a hosted one.
"""

visibility("//flutter/...")

# A package fetched from a pub registry.
HOSTED = "hosted"

# `package:flutter`: its shaders are declared in no pubspec, so it has a rule
# of its own (`flutter_framework_package`) rather than the pub-package writer.
FLUTTER_FRAMEWORK = "flutter_framework"

# The engine provides `sky_engine`'s `dart:ui`; it needs no repository.
ENGINE_PROVIDED = "engine_provided"

# The one package of that kind.
ENGINE_PACKAGE = "sky_engine"

# Any other `sdk: flutter` package: built from the pinned Flutter source by the
# pub-package writer, as a hosted package is built from its archive.
FLUTTER_SOURCE = "flutter_source"

# A `path` package: a target named by `flutter_pub.from_lock(resolve = ...)`,
# or one of `LOCAL` and `IGNORED` below.
PATH = "path"

# A package fetched from a git repository at the lock's `resolved-ref`, built
# by the pub-package writer as a hosted package is built from its archive.
GIT = "git"

# A source rules_flutter has never heard of.
UNSUPPORTED = "unsupported"

def lock_entry_kind(name, source):
    """Says who builds a lock entry.

    Args:
        name: The package name.
        source: The entry's `source:`; `"unknown"` when it has none.

    Returns:
        One of `HOSTED`, `FLUTTER_FRAMEWORK`, `ENGINE_PROVIDED`,
        `FLUTTER_SOURCE`, `PATH`, `GIT`, `UNSUPPORTED`.
    """
    if source == "hosted":
        return HOSTED
    if source == "sdk":
        if name == "flutter":
            return FLUTTER_FRAMEWORK
        if name == ENGINE_PACKAGE:
            return ENGINE_PROVIDED
        return FLUTTER_SOURCE
    if source == "path":
        return PATH
    if source == "git":
        return GIT
    return UNSUPPORTED

def supplied_by_flutter(name, info):
    """What supplies a lock entry rules_flutter provides itself, for rules_dart's `plan_pub_locks`.

    Every `sdk` entry is Flutter's: `sky_engine` the engine's, the rest the
    Flutter SDK's. A supplied package is rules_flutter's for the whole build,
    as a `resolve` target is: another lock's entry of it is not fetched.

    Args:
        name: The package name.
        info: Its lock entry, as `parse_pubspec_lock` gives it.

    Returns:
        What supplies it, as a noun phrase, or None for an entry rules_dart's
        planning decides.
    """
    kind = lock_entry_kind(name, info.get("source", "unknown"))
    if kind == ENGINE_PROVIDED:
        return "the Flutter engine"
    if kind in (FLUTTER_FRAMEWORK, FLUTTER_SOURCE):
        return "the Flutter SDK"
    return None
