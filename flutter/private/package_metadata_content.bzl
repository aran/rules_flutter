"""The name of the package metadata target a generated package's BUILD file declares.

rules_dart writes the target (`make_package_metadata_content`, and
`make_pub_member_build_content` for a pub package's member), so a package
rules_flutter fetches is declared as rules_dart's `pub` declares the same
package. The BUILD files rules_flutter writes itself (`sky_engine`'s, the
gen-l10n generator's, the goldens') name it too.
"""

visibility("//flutter/...")

# The name Gazelle gives one, and the one rules_dart's generated packages use.
METADATA_TARGET_NAME = "pubspec-metadata"
