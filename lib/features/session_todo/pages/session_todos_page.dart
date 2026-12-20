import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/session_todo_item.dart';
import '../../../core/providers/session_todo_provider.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../theme/app_font_weights.dart';
import '../widgets/session_todo_panel.dart';

/// Live view of every session that has a to-do list, newest activity first.
class SessionTodosPage extends StatelessWidget {
  const SessionTodosPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final todos = context.watch<SessionTodoProvider>();
    Map<String, String> titles = const {};
    try {
      final conversations = context.watch<ChatService>().getAllConversations();
      titles = {
        for (final conversation in conversations)
          conversation.id: conversation.title.trim(),
      };
    } catch (_) {
      titles = const {};
    }

    final entries = <_SessionEntry>[];
    for (final mapEntry in todos.itemsByConversation.entries) {
      final items = mapEntry.value;
      if (items.isEmpty) continue;
      final title = titles[mapEntry.key];
      if (title == null) continue;
      entries.add(
        _SessionEntry(
          conversationId: mapEntry.key,
          title: title.isEmpty ? l10n.statsPageUnknownTopic : title,
          items: items,
        ),
      );
    }
    final active = entries.where((entry) => entry.hasOpen).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final completed = entries.where((entry) => !entry.hasOpen).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      appBar: AppBar(
        title: Text(
          l10n.sessionTodosTitle,
          style: TextStyle(
            fontSize: 17,
            fontWeight: AppFontWeights.semibold,
            color: cs.onSurface,
          ),
        ),
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      body: entries.isEmpty
          ? _DashboardEmpty(l10n: l10n)
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
              children: [
                if (active.isNotEmpty) ...[
                  _SectionLabel(l10n.sessionTodosActive),
                  for (final entry in active)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: _SessionTodoCard(
                        key: ValueKey('session_todo_${entry.conversationId}'),
                        entry: entry,
                      ),
                    ),
                ],
                if (completed.isNotEmpty) ...[
                  _SectionLabel(l10n.sessionTodosCompleted),
                  for (final entry in completed)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: _SessionTodoCard(
                        key: ValueKey('session_todo_${entry.conversationId}'),
                        entry: entry,
                      ),
                    ),
                ],
              ],
            ),
    );
  }
}

class _SessionEntry {
  _SessionEntry({
    required this.conversationId,
    required this.title,
    required this.items,
  });

  final String conversationId;
  final String title;
  final List<SessionTodoItem> items;

  int get total => items.length;

  int get done => items.where((item) => item.isDone).length;

  bool get hasOpen => items.any((item) => !item.isDone);

  SessionTodoItem? get current {
    for (final item in items) {
      if (item.isInProgress) return item;
    }
    return null;
  }

  DateTime get updatedAt {
    var latest = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    for (final item in items) {
      if (item.updatedAt.isAfter(latest)) latest = item.updatedAt;
    }
    return latest;
  }
}

class _SessionTodoCard extends StatefulWidget {
  const _SessionTodoCard({super.key, required this.entry});

  final _SessionEntry entry;

  @override
  State<_SessionTodoCard> createState() => _SessionTodoCardState();
}

class _SessionTodoCardState extends State<_SessionTodoCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final entry = widget.entry;
    final current = entry.current;
    return SectionCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          entry.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: AppFontWeights.semibold,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                      Icon(
                        _expanded ? Lucide.ChevronDown : Lucide.ChevronRight,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: entry.total == 0
                                ? 0
                                : entry.done / entry.total,
                            minHeight: 5,
                            backgroundColor: cs.onSurface.withValues(
                              alpha: 0.08,
                            ),
                            color: entry.hasOpen
                                ? cs.primary
                                : cs.onSurfaceVariant.withValues(alpha: 0.55),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        l10n.sessionTodoProgress(entry.done, entry.total),
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                          fontWeight: AppFontWeights.medium,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      if (current != null) ...[
                        Icon(Lucide.Play, size: 12, color: cs.primary),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            l10n.sessionTodoNow(current.title),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.primary,
                              fontWeight: AppFontWeights.medium,
                            ),
                          ),
                        ),
                      ] else
                        const Spacer(),
                      Text(
                        sessionTodoRelativeTime(l10n, entry.updatedAt),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (_expanded)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: SessionTodoPanel(
                conversationId: entry.conversationId,
                embedded: true,
              ),
            ),
        ],
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 12, 4, 8),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: AppFontWeights.semibold,
          color: cs.onSurfaceVariant,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}

class _DashboardEmpty extends StatelessWidget {
  const _DashboardEmpty({required this.l10n});

  final AppLocalizations l10n;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Lucide.ListTodo,
              size: 42,
              color: cs.onSurfaceVariant.withValues(alpha: 0.5),
            ),
            const SizedBox(height: 14),
            Text(
              l10n.sessionTodosEmpty,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15,
                fontWeight: AppFontWeights.semibold,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              l10n.sessionTodosEmptyHint,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
