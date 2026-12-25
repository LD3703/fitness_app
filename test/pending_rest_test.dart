// Odpočet pauzy po odchodu z obrazovky tréninku: lišta nad spodní
// navigací (lib/ui/app_shell.dart, pendingRest v rest_timer.dart).
import 'package:fitness_app/features/workout/rest_timer.dart';
import 'package:fitness_app/l10n/app_localizations.dart';
import 'package:fitness_app/ui/app_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _app([Widget? body]) => MaterialApp(
      locale: const Locale('cs'),
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: body, bottomNavigationBar: const PendingRestBar()),
    );

void main() {
  tearDown(() => pendingRest.value = null);

  testWidgets('bez pauzy se lišta neukáže', (tester) async {
    await tester.pumpWidget(_app());
    expect(find.text('Pauza'), findsNothing);
  });

  testWidgets('běžící pauza ukáže odpočet a po konci zmizí', (tester) async {
    await tester.pumpWidget(_app());
    pendingRest.value = (
      sessionId: 1,
      endsAt: DateTime.now().add(const Duration(seconds: 90)),
      totalSeconds: 120,
    );
    await tester.pump();
    expect(find.text('Pauza'), findsOneWidget);
    expect(find.text('1:30'), findsOneWidget);
    expect(find.text('Pokračovat'), findsOneWidget);

    pendingRest.value = (
      sessionId: 1,
      endsAt: DateTime.now().subtract(const Duration(seconds: 1)),
      totalSeconds: 120,
    );
    await tester.pump();
    expect(find.text('Pauza'), findsNothing);
  });

  testWidgets('odchod z tréninku během pauzy lištu ukáže hned',
      (tester) async {
    await tester.pumpWidget(_app(const _LeavesRestOnDispose()));
    expect(find.text('Pauza'), findsNothing);

    // Obrazovka tréninku pauzu předá v dispose(), tedy uprostřed snímku.
    await tester.pumpWidget(_app());
    expect(tester.takeException(), isNull);
    // Lišta si sama řekne o další snímek.
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(find.text('Pauza'), findsOneWidget);
    pendingRest.value = null;
    await tester.pump();
  });
}

class _LeavesRestOnDispose extends StatefulWidget {
  const _LeavesRestOnDispose();

  @override
  State<_LeavesRestOnDispose> createState() => _LeavesRestOnDisposeState();
}

class _LeavesRestOnDisposeState extends State<_LeavesRestOnDispose> {
  @override
  void dispose() {
    pendingRest.value = (
      sessionId: 1,
      endsAt: DateTime.now().add(const Duration(minutes: 2)),
      totalSeconds: 120,
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
