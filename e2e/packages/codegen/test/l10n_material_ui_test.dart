// Exercises: `flutter_gen_l10n(localizations_package = "material_ui")`. The
// generated file imports material_ui's localizations, so it compiles against
// a package that lists material_ui and not flutter_localizations, and its
// delegates list carries material_ui's after the generated one.

import 'package:codegen_e2e/l10n_material_ui/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show GlobalMaterialLocalizations;

void main() {
  test("lists the generated delegate, then material_ui's", () {
    expect(AppLocalizations.localizationsDelegates, [
      AppLocalizations.delegate,
      ...GlobalMaterialLocalizations.delegates,
    ]);
  });
}
