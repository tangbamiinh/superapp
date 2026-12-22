import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/extension_entity_store.dart';
import 'package:Kelivo/core/models/subagent_run.dart';
import 'package:Kelivo/core/providers/subagent_run_provider.dart';
import 'package:Kelivo/features/subagent/widgets/subagent_runs_bar.dart';
import 'package:Kelivo/l10n/app_localizations.dart';

void main() {
  testWidgets('shows three live rows and updates when they are cancelled', (
    tester,
  ) async {
    final database = AppDatabase(NativeDatabase.memory());
    final store = ExtensionEntityStore(database);
    await database.customSelect('SELECT 1;').getSingle();
    final provider = SubagentRunProvider(store);
    addTearDown(() async {
      provider.dispose();
      await database.close();
    });
    final started = DateTime.utc(2026, 8, 7, 12);
    for (var i = 0; i < 3; i++) {
      await store.upsert(
        ExtensionEntityStore.kindSubagent,
        'lead::$i',
        SubagentRun(
          rowId: 'lead::$i',
          parentConversationId: 'lead',
          callId: '$i',
          objective: 'Compare paper $i and summarize it',
          status: 'running',
          startedAt: started.add(Duration(seconds: i)),
          childConversationId: 'child-$i',
        ).toPayload(),
        ownerId: 'lead',
      );
    }

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: ChangeNotifierProvider<SubagentRunProvider>.value(
          value: provider,
          child: const Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: SubagentRunsBar(conversationId: 'lead'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.textContaining('Compare paper 0'), findsOneWidget);
    expect(find.textContaining('Compare paper 1'), findsOneWidget);
    expect(find.textContaining('Compare paper 2'), findsOneWidget);
    expect(find.text('running'), findsNWidgets(3));

    for (var i = 0; i < 3; i++) {
      await store.upsert(
        ExtensionEntityStore.kindSubagent,
        'lead::$i',
        SubagentRun(
          rowId: 'lead::$i',
          parentConversationId: 'lead',
          callId: '$i',
          objective: 'Compare paper $i and summarize it',
          status: 'cancelled',
          startedAt: started.add(Duration(seconds: i)),
          childConversationId: 'child-$i',
        ).toPayload(),
        ownerId: 'lead',
      );
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('running'), findsNothing);
    expect(find.text('cancelled'), findsNWidgets(3));
  });
}
