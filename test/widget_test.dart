import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:deep_dive/core/theme/theme_options.dart';

void main() {
  testWidgets('App themes build cleanly with bundled offline fonts', (tester) async {
    GoogleFonts.config.allowRuntimeFetching = false;
    final theme = ThemeOptions.deepOcean.themeData;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: const Scaffold(body: Text('Below the Surface')),
      ),
    );
    await tester.runAsync(() async {
      await GoogleFonts.pendingFonts();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('Below the Surface'), findsOneWidget);
  });
}
