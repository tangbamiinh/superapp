import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/session_todo_item.dart';
import '../../../core/providers/session_todo_provider.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/custom_bottom_sheet.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../theme/app_semantic_colors.dart';
import '../../../utils/platform_utils.dart';
import '../../settings/widgets/custom_theme_widgets.dart';
import '../pages/session_todos_page.dart';
import 'session_todo_panel.dart';

/// App bar button for the active chat. A dot marks a list that still has open
/// items. Without a current conversation the button opens the dashboard.
class SessionTodoButton extends StatelessWidget {
  const SessionTodoButton({
    super.key,
    required this.conversationId,
    this.size = 20,
    this.minSize = 44,
    this.padding = const EdgeInsets.all(6),
  });

  final String? conversationId;
  final double size;
  final double minSize;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    SessionTodoProvider? provider;
    try {
      provider = Provider.of<SessionTodoProvider>(context);
    } catch (_) {
      provider = null;
    }
    final id = conversationId;
    final items = id == null
        ? const <SessionTodoItem>[]
        : (provider?.itemsFor(id) ?? const <SessionTodoItem>[]);
    final total = items.length;
    final done = items.where((item) => item.isDone).length;
    final hasOpen = items.any((item) => !item.isDone);
    final tooltip = total == 0
        ? l10n.sessionTodoTitle
        : '${l10n.sessionTodoTitle} · ${l10n.sessionTodoProgress(done, total)}';
    return IosIconButton(
      size: size,
      minSize: minSize,
      padding: padding,
      semanticLabel: l10n.sessionTodoTitle,
      tooltip: tooltip,
      builder: (color) => Stack(
        clipBehavior: Clip.none,
        children: [
          Icon(Lucide.ListTodo, size: size, color: color),
          if (total > 0)
            Positioned(
              right: -3,
              top: -3,
              child: Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: hasOpen
                      ? cs.primary
                      : cs.onSurfaceVariant.withValues(alpha: 0.5),
                ),
              ),
            ),
        ],
      ),
      onTap: () {
        if (id == null) {
          Navigator.of(context).push<void>(
            MaterialPageRoute(builder: (_) => const SessionTodosPage()),
          );
          return;
        }
        showSessionTodoPanel(context, conversationId: id);
      },
    );
  }
}

Future<void> showSessionTodoPanel(
  BuildContext context, {
  required String conversationId,
}) {
  final l10n = AppLocalizations.of(context)!;
  if (PlatformUtils.isDesktopTarget) {
    return showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final height = math.min(
          MediaQuery.sizeOf(dialogContext).height * 0.72,
          640.0,
        );
        return Dialog(
          backgroundColor: dialogContext.overlaySurface,
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            width: 520,
            height: height,
            child: Column(
              children: [
                AppDialogHeader(title: l10n.sessionTodoTitle),
                Expanded(
                  child: SessionTodoPanel(
                    conversationId: conversationId,
                    showAllSessionsLink: true,
                    onOpenAllSessions: () => _openAllSessions(dialogContext),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
  return showCustomBottomSheet<void>(
    context: context,
    title: l10n.sessionTodoTitle,
    count: Provider.of<SessionTodoProvider>(
      context,
      listen: false,
    ).itemsFor(conversationId).length,
    partialHeightFactor: 0.72,
    expandedHeightFactor: 0.92,
    builder: (sheetContext, scrollController) => SessionTodoPanel(
      conversationId: conversationId,
      scrollController: scrollController,
      showAllSessionsLink: true,
      onOpenAllSessions: () => _openAllSessions(sheetContext),
    ),
  );
}

void _openAllSessions(BuildContext hostContext) {
  final navigator = Navigator.of(hostContext);
  navigator.pop();
  navigator.push<void>(
    MaterialPageRoute(builder: (_) => const SessionTodosPage()),
  );
}
