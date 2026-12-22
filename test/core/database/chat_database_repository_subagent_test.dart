import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/database/extension_entity_store.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/subagent_conversation.dart';

void main() {
  group('hidden subagent conversations', () {
    test('conversation search and message FTS exclude child rows', () async {
      final database = AppDatabase(
        NativeDatabase.memory(setup: AppDatabase.installSearchFunctions),
      );
      final repository = ChatDatabaseRepository(database);
      await repository.ensureReady();
      addTearDown(() async {
        await repository.close();
      });
      final now = DateTime.utc(2026, 8, 7);
      final parent = Conversation(
        id: 'lead',
        title: 'Lead',
        createdAt: now,
        updatedAt: now,
        messageIds: const ['lead-msg'],
      );
      final child = Conversation(
        id: 'child',
        title: 'Helper',
        createdAt: now,
        updatedAt: now,
        messageIds: const ['child-msg'],
        extras: const {
          SubagentConversation.parentIdKey: 'lead',
          SubagentConversation.statusKey: 'done',
        },
      );
      await repository.putMigrationBatch(
        conversations: [parent, child],
        messages: [
          (
            message: ChatMessage(
              id: 'lead-msg',
              role: 'assistant',
              content: 'shared token only-lead',
              conversationId: 'lead',
              timestamp: now,
            ),
            messageOrder: 0,
          ),
          (
            message: ChatMessage(
              id: 'child-msg',
              role: 'assistant',
              content: 'shared token only-child',
              conversationId: 'child',
              timestamp: now,
            ),
            messageOrder: 0,
          ),
        ],
        toolEventsByMessageId: const {},
        geminiSignaturesByMessageId: const {},
      );
      await repository.messageSearch.catchUp();

      final conversationHits = await repository.searchConversationMatches(
        tokens: const ['shared'],
      );
      expect(conversationHits, hasLength(1));
      expect(conversationHits.single.conversationId, 'lead');

      final sharedHits = await repository.searchMessages(
        tokens: const ['shared'],
      );
      expect(sharedHits.map((hit) => hit.conversationId), ['lead']);

      final childOnlyHits = await repository.searchMessages(
        tokens: const ['only-child'],
      );
      expect(childOnlyHits, isEmpty);
      expect(
        await repository.searchConversationMatches(
          tokens: const ['only-child'],
        ),
        isEmpty,
      );
    });

    test(
      'deleteConversation on the lead deletes children in one transaction',
      () async {
        final database = AppDatabase(
          NativeDatabase.memory(setup: AppDatabase.installSearchFunctions),
        );
        final repository = ChatDatabaseRepository(database);
        await repository.ensureReady();
        addTearDown(() async {
          await repository.close();
        });
        final store = ExtensionEntityStore(database);
        final now = DateTime.utc(2026, 8, 7);
        await repository.putMigrationBatch(
          conversations: [
            Conversation(
              id: 'lead',
              title: 'Lead',
              createdAt: now,
              updatedAt: now,
              messageIds: const ['lead-msg'],
            ),
            Conversation(
              id: 'child',
              title: 'Helper',
              createdAt: now,
              updatedAt: now,
              messageIds: const ['child-msg'],
              extras: const {SubagentConversation.parentIdKey: 'lead'},
            ),
          ],
          messages: [
            (
              message: ChatMessage(
                id: 'lead-msg',
                role: 'user',
                content: 'lead',
                conversationId: 'lead',
                timestamp: now,
              ),
              messageOrder: 0,
            ),
            (
              message: ChatMessage(
                id: 'child-msg',
                role: 'assistant',
                content: 'helper',
                conversationId: 'child',
                timestamp: now,
              ),
              messageOrder: 0,
            ),
          ],
          toolEventsByMessageId: const {},
          geminiSignaturesByMessageId: const {},
        );
        await store.upsert(ExtensionEntityStore.kindSubagent, 'lead::call-1', {
          'parentConversationId': 'lead',
          'callId': 'call-1',
          'objective': 'Helper',
          'status': 'done',
          'startedAt': now.toIso8601String(),
        }, ownerId: 'lead');

        await repository.deleteConversation('lead');

        expect(await repository.getConversation('lead'), isNull);
        expect(await repository.getConversation('child'), isNull);
        expect(await repository.getMessage('lead-msg'), isNull);
        expect(await repository.getMessage('child-msg'), isNull);
        expect(
          await store.get(ExtensionEntityStore.kindSubagent, 'lead::call-1'),
          isNull,
        );
      },
    );

    test(
      'backup snapshot includes children and restore remaps the parent id',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'kelivo_subagent_merge_',
        );
        addTearDown(() async {
          if (await directory.exists()) await directory.delete(recursive: true);
        });
        final live = ChatDatabaseRepository.open(
          file: File('${directory.path}/live.sqlite'),
        );
        final sourceFile = File('${directory.path}/source.sqlite');
        final source = ChatDatabaseRepository.open(file: sourceFile);
        addTearDown(() async {
          await live.close();
          await source.close();
        });
        await live.ensureReady();
        await source.ensureReady();
        final now = DateTime.utc(2026, 8, 7, 12);

        Future<void> put(
          ChatDatabaseRepository repository,
          Conversation conversation,
          String messageId,
          String content,
        ) => repository.putMigrationBatch(
          conversations: [conversation],
          messages: [
            (
              message: ChatMessage(
                id: messageId,
                role: 'assistant',
                content: content,
                conversationId: conversation.id,
                timestamp: now,
              ),
              messageOrder: 0,
            ),
          ],
          toolEventsByMessageId: const {},
          geminiSignaturesByMessageId: const {},
        );

        // Same lead id exists locally with different content, so restore must
        // assign the imported lead a new id.
        await put(
          live,
          Conversation(
            id: 'shared',
            title: 'Local lead',
            createdAt: now,
            updatedAt: now,
            messageIds: const ['local-msg'],
          ),
          'local-msg',
          'local body',
        );
        await put(
          source,
          Conversation(
            id: 'shared',
            title: 'Backup lead',
            createdAt: now,
            updatedAt: now,
            messageIds: const ['backup-lead-msg'],
          ),
          'backup-lead-msg',
          'backup lead body',
        );
        await put(
          source,
          Conversation(
            id: 'child-1',
            title: 'Backup helper',
            createdAt: now,
            updatedAt: now,
            messageIds: const ['backup-child-msg'],
            extras: const {
              SubagentConversation.parentIdKey: 'shared',
              SubagentConversation.statusKey: 'done',
            },
          ),
          'backup-child-msg',
          'backup helper body',
        );
        await source.close();

        final report = await live.mergeBackupSnapshot(sourceFile);

        final remappedLead = report.remappedConversationIds['shared'];
        expect(remappedLead, isNotNull);
        expect(remappedLead, isNot('shared'));
        final child = await live.getConversation('child-1');
        expect(child, isNotNull);
        expect(child!.extras[SubagentConversation.parentIdKey], remappedLead);
        expect(child.extras[SubagentConversation.statusKey], 'done');
        expect(await live.getMessage('backup-child-msg'), isNotNull);
      },
    );
  });
}
