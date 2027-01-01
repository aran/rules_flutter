"""Finds the labels that this module cannot see in what the macros declared."""

def visible_labels(name, visibility = None):
    """Declares `name`, unless a target above it names a repository this module cannot see.

    Such a label fails only when Bazel follows it, and most of these targets
    are for a platform the host may not build. So this reads the attributes
    instead, which works on every host.

    Args:
        name: Name of the target, an empty filegroup.
        visibility: Target visibility.
    """
    unseen = [
        # `@@[unknown repo 'platforms' requested from @@ext_assets+]//`
        str(native.package_relative_label("@%s//:any" % repo)).removesuffix(":any")
        for repo in ["platforms", "rules_flutter"]
    ]
    found = [
        "%s of %s: %s" % (attribute, target, value)
        for target, attributes in native.existing_rules().items()
        for attribute, value in attributes.items()
        if any([repo in repr(value) for repo in unseen])
    ]
    if found:
        fail("labels this module cannot see:\n" + "\n".join(found))
    native.filegroup(name = name, visibility = visibility)
