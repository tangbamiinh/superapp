import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/session_todo_item.dart';
import '../../../core/providers/session_todo_provider.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_checkbox.dart';
import '../../../shared/widgets/ios_form_text_field.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/ios_text_button.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';

/// Formatted "updated" label shared by the panel and the dashboard.
String sessionTodoRelativeTime(AppLocalizations l10n, DateTime at) {
  final delta = DateTime.now().toUtc().difference(at.toUtc());
  if (delta.inMinutes < 1) return l10n.memoryOrganizeJustNow;
  if (delta.inHours < 1) return l10n.memoryOrganizeMinutesAgo(delta.inMinutes);
  if (delta.inDays < 1) return l10n.memoryOrganizeHoursAgo(delta.inHours);
  return l10n.memoryOrganizeDaysAgo(delta.inDays);
}

/// Shown inside the per-chat sheet/dialog and inside an expanded dashboard
/// card. Both hosts watch [SessionTodoProvider], so tool writes and user
/// edits appear without a refresh.
class SessionTodoPanel extends StatefulWidget {
  const SessionTodoPanel({
    super.key,
    required this.conversationId,
    this.scrollController,
    this.showAllSessionsLink = false,
    this.onOpenAllSessions,
    this.embedded = false,
  });

  final String conversationId;
  final ScrollController? scrollController;
  final bool showAllSessionsLink;
  final VoidCallback? onOpenAllSessions;

  /// True when the panel sits inside another scroll view (dashboard cards).
  /// The item list then shrink-wraps and never scrolls on its own.
  final bool embedded;

  @override
  State<SessionTodoPanel> createState() => _SessionTodoPanelState();
}

class _SessionTodoPanelState extends State<SessionTodoPanel> {
  final TextEditingController _addController = TextEditingController();

  @override
  void dispose() {
    _addController.dispose();
    super.dispose();
  }

  Future<void> _submitAdd() async {
    final text = _addController.text.trim();
    if (text.isEmpty) return;
    _addController.clear();
    await context.read<SessionTodoProvider>().addItem(
      widget.conversationId,
      text,
    );
  }

  Future<void> _editTitle(SessionTodoItem item) async {
    final l10n = AppLocalizations.of(context)!;
    final controller = TextEditingController(text: item.title);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          scrollable: true,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          backgroundColor: ctx.overlaySurface,
          title: Text(l10n.sessionTodoEditItem),
          content: SizedBox(
            width: 360,
            child: IosFormTextField(
              label: l10n.sessionTodoEditItem,
              controller: controller,
              autofocus: true,
              onSubmitted: (value) => Navigator.of(ctx).pop(value),
            ),
          ),
          actions: [
            IosTextButton(
              label: l10n.homePageCancel,
              onPressed: () => Navigator.of(ctx).pop(),
              color: cs.onSurfaceVariant,
            ),
            IosTextButton(
              label: l10n.assistantRegexSaveAction,
              onPressed: () => Navigator.of(ctx).pop(controller.text),
            ),
          ],
        );
      },
    );
    controller.dispose();
    if (!mounted || result == null) return;
    await context.read<SessionTodoProvider>().updateItem(
      widget.conversationId,
      item.id,
      title: result,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final provider = context.watch<SessionTodoProvider>();
    final items = provider.itemsFor(widget.conversationId);
    final total = items.length;
    final done = items.where((item) => item.isDone).length;
    final list = total == 0
        ? _EmptyState(l10n: l10n)
        : ListView.builder(
            controller: widget.scrollController,
            shrinkWrap: true,
            physics: widget.embedded
                ? const NeverScrollableScrollPhysics()
                : null,
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
            itemCount: total,
            itemBuilder: (context, index) {
              final item = items[index];
              return _TodoItemTile(
                item: item,
                onToggleDone: (value) => provider.updateItem(
                  widget.conversationId,
                  item.id,
                  status: value
                      ? SessionTodoStatus.done
                      : SessionTodoStatus.pending,
                ),
                onToggleProgress: () => provider.updateItem(
                  widget.conversationId,
                  item.id,
                  status: item.isInProgress
                      ? SessionTodoStatus.pending
                      : SessionTodoStatus.inProgress,
                ),
                onEdit: () => _editTitle(item),
                onDelete: () =>
                    provider.deleteItem(widget.conversationId, item.id),
              );
            },
          );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.showAllSessionsLink)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    total == 0 ? '' : l10n.sessionTodoProgress(done, total),
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onSurfaceVariant,
                      fontWeight: AppFontWeights.medium,
                    ),
                  ),
                ),
                if (widget.onOpenAllSessions != null)
                  IosTextButton(
                    label: l10n.sessionTodoAllSessions,
                    onPressed: widget.onOpenAllSessions,
                  ),
              ],
            ),
          ),
        if (total > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: done / total,
                minHeight: 5,
                backgroundColor: cs.onSurface.withValues(alpha: 0.08),
                color: cs.primary,
              ),
            ),
          ),
        if (widget.embedded) list else Flexible(child: list),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 4, 12),
          child: IosFormTextField(
            label: l10n.sessionTodoAddHint,
            controller: _addController,
            hintText: l10n.sessionTodoAddHint,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submitAdd(),
            outerPadding: const EdgeInsets.symmetric(horizontal: 4),
            suffix: IosIconButton(
              icon: Lucide.Plus,
              size: 18,
              padding: const EdgeInsets.all(6),
              semanticLabel: l10n.sessionTodoAddHint,
              onTap: _submitAdd,
            ),
          ),
        ),
      ],
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.l10n});

  final AppLocalizations l10n;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Lucide.ListTodo,
            size: 34,
            color: cs.onSurfaceVariant.withValues(alpha: 0.55),
          ),
          const SizedBox(height: 10),
          Text(
            l10n.sessionTodoEmpty,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14,
              fontWeight: AppFontWeights.semibold,
              color: cs.onSurface,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            l10n.sessionTodoEmptyHint,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _TodoItemTile extends StatelessWidget {
  const _TodoItemTile({
    required this.item,
    required this.onToggleDone,
    required this.onToggleProgress,
    required this.onEdit,
    required this.onDelete,
  });

  final SessionTodoItem item;
  final ValueChanged<bool> onToggleDone;
  final VoidCallback onToggleProgress;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final done = item.isDone;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: IosCheckbox(
              value: done,
              semanticLabel: item.title,
              onChanged: onToggleDone,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: onEdit,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: item.isInProgress
                            ? AppFontWeights.semibold
                            : AppFontWeights.medium,
                        color: done
                            ? cs.onSurfaceVariant.withValues(alpha: 0.7)
                            : cs.onSurface,
                        decoration: done
                            ? TextDecoration.lineThrough
                            : TextDecoration.none,
                      ),
                    ),
                    if (item.isInProgress)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          l10n.sessionTodoInProgress,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: AppFontWeights.semibold,
                            color: cs.primary,
                          ),
                        ),
                      ),
                    if (item.note.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          item.note,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                            height: 1.3,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (!done)
            IosIconButton(
              icon: item.isInProgress ? Lucide.Pause : Lucide.Play,
              size: 15,
              tooltip: item.isInProgress
                  ? l10n.sessionTodoMarkPending
                  : l10n.sessionTodoMarkInProgress,
              semanticLabel: item.isInProgress
                  ? l10n.sessionTodoMarkPending
                  : l10n.sessionTodoMarkInProgress,
              onTap: onToggleProgress,
            ),
          IosIconButton(
            icon: Lucide.Trash2,
            size: 15,
            tooltip: l10n.sessionTodoDelete,
            semanticLabel: l10n.sessionTodoDelete,
            onTap: onDelete,
          ),
        ],
      ),
    );
  }
}
