import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/features/home/services/local_tools_service.dart';

const _assistant = Assistant(
  id: 'todo',
  name: 'Todo',
  localToolIds: [LocalToolNames.sessionTodo],
);

void main() {
  test('session_todo definition exposes the full-list schema', () {
    final def = LocalToolsService.definitionFor(LocalToolNames.sessionTodo);
    final function = def['function'] as Map<String, dynamic>;
    expect(function['name'], LocalToolNames.sessionTodo);
    final parameters = function['parameters'] as Map<String, dynamic>;
    expect(parameters['required'], ['todos']);
    final todos = (parameters['properties'] as Map)['todos'] as Map;
    expect(todos['type'], 'array');
    final item = todos['items'] as Map;
    final status = (item['properties'] as Map)['status'] as Map;
    expect(status['enum'], ['pending', 'in_progress', 'done']);
  });

  test('session_todo routes to the conversation runner', () async {
    final result = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.sessionTodo,
      {
        'todos': [
          {'title': 'One', 'status': 'pending'},
        ],
      },
      _assistant,
      onSessionTodoTool: (args) async =>
          jsonEncode({'status': 'ok', 'count': (args['todos'] as List).length}),
    );
    expect(jsonDecode(result!), {'status': 'ok', 'count': 1});
  });

  test('session_todo reports a missing runner instead of throwing', () async {
    final result = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.sessionTodo,
      const {'todos': <Object>[]},
      _assistant,
    );
    expect(jsonDecode(result!)['status'], 'error');
  });
}
