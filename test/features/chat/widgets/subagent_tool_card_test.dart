import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/providers/tts_provider.dart';
import 'package:Kelivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Kelivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Kelivo/features/home/services/local_tools_service.dart';
import 'package:Kelivo/features/home/services/tool_approval_service.dart';
import 'package:Kelivo/l10n/app_localizations.dart';

import '../../../support/business_test_harness.dart';

void main() {
  late SettingsProvider settings;

  setUp(() async {
    final harness = await createBusinessTestHarness();
    settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    await settings.setCollapseThinkingSteps(false);
    await settings.setShowModelTimestamp(false);
  });

  tearDown(() => settings.dispose());

  Future<void> pump(
    WidgetTester tester,
    ToolUIPart part, {
    bool streaming = false,
  }) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider(create: (_) => ToolApprovalService()),
          ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
          ChangeNotifierProvider(
            create: (_) =>
                TtsProvider(preferences: createBusinessTestPreferences()),
          ),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ChatMessageWidget(
                message: ChatMessage(
                  id: 'message',
                  conversationId: 'chat',
                  role: 'assistant',
                  isStreaming: streaming,
                ),
                toolParts: [part],
                showModelIcon: false,
                showTokenStats: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  ToolUIPart part({
    String objective = 'Compare two papers',
    String? content,
    bool loading = false,
  }) => ToolUIPart(
    id: 'sub-1',
    toolName: LocalToolNames.subagent,
    arguments: {'objective': objective, 'output_format': 'bullets'},
    loading: loading,
    content:
        content ??
        jsonEncode({
          'status': 'done',
          'text': 'HELPER OUTPUT',
          'tool_calls': 2,
          'elapsed_ms': 12,
        }),
  );

  testWidgets('subagent card shows a collapsed objective row and expands', (
    tester,
  ) async {
    await pump(tester, part());
    expect(find.text('Subagent: Compare two papers'), findsOneWidget);
    expect(find.byType(SelectableText), findsNothing);

    await tester.tap(find.text('Subagent: Compare two papers'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final output = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(output.data, 'HELPER OUTPUT');
  });

  testWidgets('subagent card shortens a long objective head', (tester) async {
    await pump(
      tester,
      part(
        objective:
            'Read every section of the design document and summarize the '
            'open questions for the lead agent in a short list',
      ),
    );
    expect(find.textContaining('Subagent: Read every section'), findsOneWidget);
    expect(find.textContaining('…'), findsOneWidget);
  });

  testWidgets('subagent card shows a loading row before a result', (
    tester,
  ) async {
    await pump(tester, part(content: '', loading: true), streaming: true);
    expect(find.text('Subagent: Compare two papers'), findsOneWidget);
    await tester.tap(find.text('Subagent: Compare two papers'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('(No result yet)'), findsOneWidget);
  });
}
