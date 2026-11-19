import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

/// What a web integration test fetches its fonts from: its own server, not
/// Google's font CDN (`fonts.gstatic.com`), which a test on a machine that
/// cannot reach it would wait on.
///
/// An emoji is a glyph no font the app loads covers, so drawing one makes the
/// engine fetch a Noto fallback font; the browser's own record of what it
/// fetched says from where.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets("a glyph no loaded font covers comes from the test's fonts", (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('\u{1F600}'))),
      ),
    );

    // The engine asks for the font after laying the text out, so the request
    // is awaited in real time, up to a ceiling.
    await tester.runAsync(
      () => _fetched('/notocoloremoji/').timeout(
        const Duration(seconds: 30),
        onTimeout: () => fail(
          'the page fetched no emoji font. It fetched: '
          '${_allFetched().map((uri) => uri.path.split('/').last).join(', ')}',
        ),
      ),
    );

    final fetched = _allFetched();
    final fallbacks = fetched.where(
      (uri) => uri.path.contains('/fallback_fonts/'),
    );
    expect(fallbacks, isNotEmpty);
    for (final uri in fallbacks) {
      expect(uri.origin, Uri.base.origin, reason: '$uri');
    }
    expect(
      fetched.where((uri) => uri.host.endsWith('gstatic.com')),
      isEmpty,
      reason: "a font came from Google's CDN",
    );
  });

  testWidgets("Roboto loads from the page's own origin", (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('Roboto'))),
      ),
    );
    await tester.pumpAndSettle();

    final roboto = _allFetched().where(
      (uri) => uri.path.split('/').last.startsWith('Roboto'),
    );
    expect(roboto, isNotEmpty, reason: 'the page did not load Roboto');
    for (final uri in roboto) {
      expect(uri.origin, Uri.base.origin, reason: '$uri');
    }
  });
}

/// Completes when the page has fetched a URL whose path contains [fragment]:
/// one it already has, or the next the browser reports.
Future<void> _fetched(String fragment) {
  final seen = Completer<void>();
  final observer =
      (globalContext['PerformanceObserver']! as JSFunction)
          .callAsConstructor<JSObject>(
            ((JSObject list, JSObject observer) {
              final entries = list.callMethod<JSArray<JSObject>>(
                'getEntries'.toJS,
              );
              if (_urisOf(entries).any((uri) => uri.path.contains(fragment)) &&
                  !seen.isCompleted) {
                seen.complete();
              }
            }).toJS,
          )
        ..callMethod(
          'observe'.toJS,
          {'type': 'resource', 'buffered': true}.jsify(),
        );
  return seen.future.whenComplete(() => observer.callMethod('disconnect'.toJS));
}

/// What the page has fetched so far, by the browser's own record.
List<Uri> _allFetched() {
  final performance = globalContext['performance']! as JSObject;
  return _urisOf(
    performance.callMethod<JSArray<JSObject>>(
      'getEntriesByType'.toJS,
      'resource'.toJS,
    ),
  );
}

List<Uri> _urisOf(JSArray<JSObject> entries) => [
  for (final entry in entries.toDart)
    Uri.parse((entry['name']! as JSString).toDart),
];
