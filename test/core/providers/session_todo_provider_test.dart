import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/extension_entity_store.dart';
import 'package:Kelivo/core/models/session_todo_item.dart';
import 'package:Kelivo/core/providers/session_todo_provider.dart';

void main() {
  late AppDatabase database;
  late ExtensionEntityStore store;
  late SessionTodoProvider provider;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    store = ExtensionEntityStore(database);
    await database.customSelect('SELECT 1;').getSingle();
    provider = SessionTodoProvider(store);
    await _waitFor(() => provider.loaded);
  });

  tearDown(() async {
    provider.dispose();
    await database.close();
  });

  test(
    'applyAssistantList creates, updates, and returns the merged list',
    () async {
      final first = await provider.applyAssistantList('chat-1', {
        'todos': [
          {'title': 'Plan the change', 'status': 'in_progress'},
          {'title': 'Build the change', 'status': 'pending'},
        ],
      });
      expect(first['status'], 'ok');
      expect((first['items'] as List), hasLength(2));
      expect(first['progress'], {'done': 0, 'total': 2});
      final ids = [
        for (final item in (first['items'] as List).cast<Map>())
          item['id'] as String,
      ];
      await _waitFor(() => provider.itemsFor('chat-1').length == 2);
      expect(provider.itemsFor('chat-1').first.isInProgress, isTrue);

      final second = await provider.applyAssistantList('chat-1', {
        'todos': [
          {'id': ids[0], 'title': 'Plan the change', 'status': 'done'},
          {'id': ids[1], 'title': 'Build the change', 'status': 'in_progress'},
        ],
      });
      expect(second['progress'], {'done': 1, 'total': 2});
      final updated = (second['items'] as List).cast<Map>();
      expect(updated[0]['id'], ids[0]);
      expect(updated[1]['id'], ids[1]);
      expect(updated[1]['status'], 'in_progress');
    },
  );

  test('a user change wins over a stale assistant write, then yields', () async {
    final first = await provider.applyAssistantList('chat-2', {
      'todos': [
        {'title': 'Write tests', 'status': 'pending'},
      ],
    });
    final id = ((first['items'] as List).single as Map)['id'] as String;

    await provider.updateItem('chat-2', id, status: SessionTodoStatus.done);

    // The assistant call was already in flight and still says pending.
    final stale = await provider.applyAssistantList('chat-2', {
      'todos': [
        {'id': id, 'title': 'Write tests', 'status': 'pending'},
      ],
    });
    expect(((stale['items'] as List).single as Map)['status'], 'done');
    expect(stale['progress'], {'done': 1, 'total': 1});

    // A later call after the tool result sees the user's state and reopens it.
    final deliberate = await provider.applyAssistantList('chat-2', {
      'todos': [
        {'id': id, 'title': 'Write tests', 'status': 'pending'},
      ],
    });
    expect(((deliberate['items'] as List).single as Map)['status'], 'pending');
  });

  test('keeps user-added items and drops removed assistant items', () async {
    await provider.addItem('chat-3', 'Ask Minh for the key');
    await _waitFor(() => provider.itemsFor('chat-3').length == 1);

    final first = await provider.applyAssistantList('chat-3', {
      'todos': [
        {'title': 'Step one', 'status': 'pending'},
      ],
    });
    final items = (first['items'] as List).cast<Map>();
    expect(items, hasLength(2));
    final userItem = items.firstWhere(
      (item) => item['title'] == 'Ask Minh for the key',
    );
    final stepId = items.firstWhere(
      (item) => item['title'] == 'Step one',
    )['id'];

    final second = await provider.applyAssistantList('chat-3', {
      'todos': [
        {'id': stepId, 'title': 'Step one', 'status': 'done'},
        {
          'id': userItem['id'],
          'title': 'Ask Minh for the key',
          'status': 'pending',
        },
      ],
    });
    expect((second['items'] as List), hasLength(2));

    final third = await provider.applyAssistantList('chat-3', {
      'todos': [
        {'id': stepId, 'title': 'Step one', 'status': 'done'},
      ],
    });
    expect((third['items'] as List), hasLength(1));
    await _waitFor(() => provider.itemsFor('chat-3').length == 1);
  });

  test('user edits stay inside the owning conversation', () async {
    final first = await provider.applyAssistantList('chat-a', {
      'todos': [
        {'title': 'Owned item', 'status': 'pending'},
      ],
    });
    final id = ((first['items'] as List).single as Map)['id'] as String;

    await provider.updateItem('chat-b', id, status: SessionTodoStatus.done);
    await provider.deleteItem('chat-b', id);
    await _waitFor(() => provider.itemsFor('chat-a').length == 1);
    expect(provider.itemsFor('chat-a').single.isDone, isFalse);

    await provider.deleteItem('chat-a', id);
    await _waitFor(() => provider.itemsFor('chat-a').isEmpty);
  });
}

Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}
