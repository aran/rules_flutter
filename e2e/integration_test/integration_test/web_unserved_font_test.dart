import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// A page that asks its server for a font the test does not serve: what an
/// engine with a font list other than the release's does. The case passes, as
/// the engine's own case would (it logs the 404 and draws boxes); the run
/// fails, naming the path.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the engine asks for a font the test does not serve', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final response = await globalContext
          .callMethod<JSPromise<JSObject>>(
            'fetch'.toJS,
            'fallback_fonts/notosans/v1/not_in_the_set.woff2'.toJS,
          )
          .toDart;
      expect((response['status']! as JSNumber).toDartInt, 404);
    });
  });
}
