import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/extension_entity_store.dart';
import 'package:Kelivo/core/providers/session_todo_provider.dart';
import 'package:Kelivo/features/session_todo/widgets/session_todo_panel.dart';
import 'package:Kelivo/icons/lucide_adapter.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/ios_checkbox.dart';

void main() {
  late AppDatabase database;
  late SessionTodoProvider provider;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    await database.customSelect('SELECT 1;').getSingle();
    provider = SessionTodoProvider(ExtensionEntityStore(database));
    await _waitFor(() => provider.loaded);
  });

  tearDown(() async {
    provider.dispose();
    await database.close();
  });

  Widget harness() {
    return ChangeNotifierProvider<SessionTodoProvider>.value(
      value: provider,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(
          body: SizedBox(
            height: 480,
            child: SessionTodoPanel(
              conversationId: 'chat-1',
              showAllSessionsLink: true,
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('empty panel shows the hint and adds an item', (tester) async {
    await tester.pumpWidget(harness());
    expect(find.text('No to-do list for this session yet.'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Buy milk');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.runAsync(
      () => _waitFor(() => provider.itemsFor('chat-1').length == 1),
    );
    await tester.pump();
    expect(find.text('Buy milk'), findsOneWidget);
  });

  testWidgets('panel shows progress and toggles an item done', (tester) async {
    await provider.applyAssistantList('chat-1', {
      'todos': [
        {'title': 'First step', 'status': 'in_progress'},
        {'title': 'Second step', 'status': 'pending'},
      ],
    });
    await tester.runAsync(
      () => _waitFor(() => provider.itemsFor('chat-1').length == 2),
    );

    await tester.pumpWidget(harness());
    expect(find.text('First step'), findsOneWidget);
    expect(find.text('In progress'), findsOneWidget);
    expect(find.text('0 of 2 done'), findsOneWidget);

    await tester.tap(find.byType(IosCheckbox).first);
    await tester.runAsync(
      () => _waitFor(() => provider.itemsFor('chat-1').first.isDone),
    );
    await tester.pump();
    expect(find.text('1 of 2 done'), findsOneWidget);

    await tester.tap(find.byIcon(Lucide.Play).first);
    await tester.runAsync(
      () => _waitFor(() => provider.itemsFor('chat-1')[1].isInProgress),
    );
    await tester.pump();
    expect(find.text('In progress'), findsOneWidget);
  });
}

Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}
