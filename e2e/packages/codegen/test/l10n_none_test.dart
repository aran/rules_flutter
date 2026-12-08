// Exercises: `flutter_gen_l10n(localizations_package = "none")`. The generated
// file imports no framework localizations, so it compiles with neither
// flutter_localizations nor a UI package, and its delegates list holds the
// generated delegate alone.

import 'package:codegen_e2e/l10n_none/app_localizations.dart';
import 'package:codegen_e2e/l10n_none/app_localizations_es.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('lists the generated delegate alone', () {
    expect(AppLocalizations.localizationsDelegates, [
      AppLocalizations.delegate,
    ]);
  });

  test('still localizes', () {
    expect(AppLocalizationsEs().greeting('Ana'), '¡Hola, Ana!');
  });
}
