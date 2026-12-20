import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../database/extension_entity_store.dart';
import '../models/session_todo_item.dart';

/// Live to-do lists, one per chat session.
///
/// Rows live in `extension_entity_rows` with kind
/// [ExtensionEntityStore.kindSessionTodo] and `ownerId` set to the
/// conversation id. [watchKind] drives the in-memory cache, so every panel
/// and the sessions dashboard update as soon as the assistant tool or the
/// user writes an item.
class SessionTodoProvider extends ChangeNotifier {
  SessionTodoProvider(this._store) {
    _subscription = _store
        .watchKind(ExtensionEntityStore.kindSessionTodo)
        .listen(
          _applySnapshot,
          onError: (Object error, StackTrace stack) {
            debugPrint('SessionTodoProvider watch failed: $error');
          },
        );
  }

  static const Uuid _uuid = Uuid();

  final ExtensionEntityStore _store;
  StreamSubscription<List<ExtensionEntity>>? _subscription;
  Map<String, List<SessionTodoItem>> _itemsByConversation = const {};
  final Map<String, DateTime> _lastToolApplyAt = {};
  bool _loaded = false;

  bool get loaded => _loaded;

  Map<String, List<SessionTodoItem>> get itemsByConversation =>
      _itemsByConversation;

  List<SessionTodoItem> itemsFor(String conversationId) =>
      _itemsByConversation[conversationId] ?? const <SessionTodoItem>[];

  DateTime? lastUpdatedFor(String conversationId) {
    DateTime? latest;
    for (final item in itemsFor(conversationId)) {
      if (latest == null || item.updatedAt.isAfter(latest)) {
        latest = item.updatedAt;
      }
    }
    return latest;
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    super.dispose();
  }

  void _applySnapshot(List<ExtensionEntity> entities) {
    final grouped = <String, List<SessionTodoItem>>{};
    for (final entity in entities) {
      final ownerId = entity.ownerId;
      if (ownerId == null || ownerId.isEmpty) continue;
      final title = (entity.payload['title'] ?? '').toString().trim();
      if (title.isEmpty) continue;
      grouped
          .putIfAbsent(ownerId, () => <SessionTodoItem>[])
          .add(SessionTodoItem.fromJson(entity.id, entity.payload));
    }
    _itemsByConversation = grouped;
    _loaded = true;
    notifyListeners();
  }

  /// Applies a full list sent by the assistant through the `session_todo`
  /// tool. The assistant keeps stable ids and statuses from the previous tool
  /// result. A user change made after the last tool call wins over a stale
  /// assistant write. User-created items the assistant did not mention stay.
  Future<Map<String, dynamic>> applyAssistantList(
    String conversationId,
    Map<String, dynamic> args,
  ) async {
    final rawTodos = args['todos'];
    if (rawTodos is! List) {
      return {
        'status': 'error',
        'error': 'todos must be an array of item objects',
      };
    }
    final now = DateTime.now().toUtc();
    final lastApply = _lastToolApplyAt[conversationId];
    return _store.transaction(() async {
      final entities = await _store.listByOwner(
        ExtensionEntityStore.kindSessionTodo,
        conversationId,
      );
      final existing = <String, ExtensionEntity>{
        for (final entity in entities) entity.id: entity,
      };
      final existingItems = <String, SessionTodoItem>{
        for (final entity in entities)
          entity.id: SessionTodoItem.fromJson(entity.id, entity.payload),
      };
      final usedIds = <String>{};
      final result = <SessionTodoItem>[];

      for (final raw in rawTodos) {
        if (raw is! Map) continue;
        final title = (raw['title'] ?? '').toString().trim();
        if (title.isEmpty) continue;
        final status = SessionTodoStatus.fromWire(raw['status']);
        final note = (raw['note'] ?? '').toString().trim();
        final rawId = (raw['id'] ?? '').toString().trim();

        String? matchedId;
        if (rawId.isNotEmpty &&
            existing.containsKey(rawId) &&
            !usedIds.contains(rawId)) {
          matchedId = rawId;
        } else if (rawId.isEmpty) {
          final normalized = title.toLowerCase();
          for (final item in existingItems.values) {
            if (usedIds.contains(item.id)) continue;
            if (item.title.toLowerCase() == normalized) {
              matchedId = item.id;
              break;
            }
          }
        }

        if (matchedId == null) {
          result.add(
            SessionTodoItem(
              id: _uuid.v4(),
              title: title,
              status: status,
              note: note,
              createdBy: SessionTodoAuthor.assistant,
              updatedBy: SessionTodoAuthor.assistant,
              createdAt: now,
              updatedAt: now,
            ),
          );
          continue;
        }

        usedIds.add(matchedId);
        final old = existingItems[matchedId]!;
        final userProtected =
            old.updatedBy == SessionTodoAuthor.user &&
            (lastApply == null || old.updatedAt.isAfter(lastApply));
        final nextTitle = userProtected && title != old.title
            ? old.title
            : title;
        final nextStatus = userProtected && status != old.status
            ? old.status
            : status;
        final nextNote = userProtected && note != old.note ? old.note : note;
        final changed =
            nextTitle != old.title ||
            nextStatus != old.status ||
            nextNote != old.note;
        result.add(
          old.copyWith(
            title: nextTitle,
            status: nextStatus,
            note: nextNote,
            updatedBy: changed ? SessionTodoAuthor.assistant : old.updatedBy,
            acknowledgedByAssistant: true,
            updatedAt: changed ? now : old.updatedAt,
          ),
        );
      }

      // Keep user-added items the assistant has not listed yet. After the
      // assistant includes an item once, omitting it removes the item.
      for (final old in existingItems.values) {
        if (usedIds.contains(old.id)) continue;
        if (old.createdBy == SessionTodoAuthor.user &&
            !old.acknowledgedByAssistant) {
          result.add(old);
        }
      }

      final keepIds = {for (final item in result) item.id};
      for (final entity in entities) {
        if (!keepIds.contains(entity.id)) {
          await _store.delete(ExtensionEntityStore.kindSessionTodo, entity.id);
        }
      }
      for (var index = 0; index < result.length; index++) {
        final item = result[index];
        await _store.upsert(
          ExtensionEntityStore.kindSessionTodo,
          item.id,
          item.toJson(),
          sortOrder: index,
          ownerId: conversationId,
        );
      }
      _lastToolApplyAt[conversationId] = now;
      return {
        'status': 'ok',
        'items': [
          for (final item in result)
            {
              'id': item.id,
              'title': item.title,
              'status': item.status.wireName,
              if (item.note.isNotEmpty) 'note': item.note,
            },
        ],
        'progress': {
          'done': result.where((item) => item.isDone).length,
          'total': result.length,
        },
      };
    });
  }

  Future<void> addItem(String conversationId, String title) async {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    final entities = await _store.listByOwner(
      ExtensionEntityStore.kindSessionTodo,
      conversationId,
    );
    var nextOrder = 0;
    for (final entity in entities) {
      if (entity.sortOrder >= nextOrder) nextOrder = entity.sortOrder + 1;
    }
    final now = DateTime.now().toUtc();
    final item = SessionTodoItem(
      id: _uuid.v4(),
      title: trimmed,
      status: SessionTodoStatus.pending,
      createdBy: SessionTodoAuthor.user,
      updatedBy: SessionTodoAuthor.user,
      createdAt: now,
      updatedAt: now,
    );
    await _store.upsert(
      ExtensionEntityStore.kindSessionTodo,
      item.id,
      item.toJson(),
      sortOrder: nextOrder,
      ownerId: conversationId,
    );
  }

  Future<void> updateItem(
    String conversationId,
    String itemId, {
    String? title,
    SessionTodoStatus? status,
    String? note,
  }) async {
    final entity = await _ownedEntity(conversationId, itemId);
    if (entity == null) return;
    final old = SessionTodoItem.fromJson(entity.id, entity.payload);
    final nextTitle = title != null && title.trim().isNotEmpty
        ? title.trim()
        : old.title;
    final nextNote = note != null ? note.trim() : old.note;
    final nextStatus = status ?? old.status;
    if (nextTitle == old.title &&
        nextNote == old.note &&
        nextStatus == old.status) {
      return;
    }
    final next = old.copyWith(
      title: nextTitle,
      note: nextNote,
      status: nextStatus,
      updatedBy: SessionTodoAuthor.user,
      updatedAt: DateTime.now().toUtc(),
    );
    await _store.upsert(
      ExtensionEntityStore.kindSessionTodo,
      next.id,
      next.toJson(),
      sortOrder: entity.sortOrder,
      ownerId: conversationId,
    );
  }

  Future<void> deleteItem(String conversationId, String itemId) async {
    final entity = await _ownedEntity(conversationId, itemId);
    if (entity == null) return;
    await _store.delete(ExtensionEntityStore.kindSessionTodo, itemId);
  }

  Future<void> clearForConversation(String conversationId) async {
    _lastToolApplyAt.remove(conversationId);
    await _store.deleteByOwner(
      ExtensionEntityStore.kindSessionTodo,
      conversationId,
    );
  }

  Future<ExtensionEntity?> _ownedEntity(
    String conversationId,
    String itemId,
  ) async {
    final entity = await _store.get(
      ExtensionEntityStore.kindSessionTodo,
      itemId,
    );
    if (entity == null || entity.ownerId != conversationId) return null;
    return entity;
  }
}
