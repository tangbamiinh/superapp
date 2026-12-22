import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/extension_entity_store.dart';
import 'package:Kelivo/core/models/subagent_run.dart';
import 'package:Kelivo/core/providers/subagent_run_provider.dart';

void main() {
  late AppDatabase database;
  late ExtensionEntityStore store;
  late SubagentRunProvider provider;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    store = ExtensionEntityStore(database);
    await database.customSelect('SELECT 1;').getSingle();
    provider = SubagentRunProvider(store);
    await _waitFor(() => provider.loaded);
  });

  tearDown(() async {
    provider.dispose();
    await database.close();
  });

  test('watches live rows and groups them by lead conversation', () async {
    final started = DateTime.utc(2026, 8, 7, 12);
    for (var i = 0; i < 3; i++) {
      await store.upsert(
        ExtensionEntityStore.kindSubagent,
        'lead::$i',
        SubagentRun(
          rowId: 'lead::$i',
          parentConversationId: 'lead',
          callId: '$i',
          objective: 'Task $i',
          status: 'running',
          startedAt: started.add(Duration(seconds: i)),
          childConversationId: 'child-$i',
        ).toPayload(),
        ownerId: 'lead',
      );
    }
    await _waitFor(() => provider.runsFor('lead').length == 3);
    expect(provider.hasActive('lead'), isTrue);
    expect(provider.runsFor('lead').map((run) => run.objective), [
      'Task 0',
      'Task 1',
      'Task 2',
    ]);

    await store.upsert(
      ExtensionEntityStore.kindSubagent,
      'lead::1',
      SubagentRun(
        rowId: 'lead::1',
        parentConversationId: 'lead',
        callId: '1',
        objective: 'Task 1',
        status: 'done',
        startedAt: started.add(const Duration(seconds: 1)),
        childConversationId: 'child-1',
        elapsedMs: 42,
      ).toPayload(),
      ownerId: 'lead',
    );
    await _waitFor(() => provider.runsFor('lead')[1].status == 'done');
    expect(provider.runsFor('lead')[1].elapsedMs, 42);

    await store.delete(ExtensionEntityStore.kindSubagent, 'lead::0');
    await _waitFor(() => provider.runsFor('lead').length == 2);
    expect(provider.runsFor('other'), isEmpty);
  });

  test('ignores malformed rows without a parent conversation', () async {
    await store.upsert(ExtensionEntityStore.kindSubagent, 'orphan', const {
      'status': 'running',
      'objective': 'No parent',
    }, ownerId: 'lead');
    await _waitFor(() => provider.loaded);
    expect(provider.runsByParent, isEmpty);
  });
}

Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}
