import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/subagent_run.dart';
import '../../../core/providers/subagent_run_provider.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';

/// Live helper rows for the current lead conversation.
///
/// Reads the watched `subagent` extension rows through [SubagentRunProvider].
/// Each row shows the objective head and its current status.
class SubagentRunsBar extends StatelessWidget {
  const SubagentRunsBar({super.key, required this.conversationId});

  final String? conversationId;

  @override
  Widget build(BuildContext context) {
    final id = conversationId;
    if (id == null || id.isEmpty) return const SizedBox.shrink();
    SubagentRunProvider? provider;
    try {
      provider = Provider.of<SubagentRunProvider>(context);
    } catch (_) {
      return const SizedBox.shrink();
    }
    final runs = provider.runsFor(id);
    if (runs.isEmpty) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Container(
        decoration: BoxDecoration(
          color: cs.surface.withValues(alpha: 0.88),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.55)),
        ),
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final run in runs)
              _SubagentRunRow(run: run, title: l10n.subagentTitle),
          ],
        ),
      ),
    );
  }
}

class _SubagentRunRow extends StatelessWidget {
  const _SubagentRunRow({required this.run, required this.title});

  final SubagentRun run;
  final String title;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final statusColor = switch (run.status) {
      'done' => cs.primary,
      'failed' || 'timeout' || 'too_many_calls' => cs.error,
      'cancelled' => cs.onSurfaceVariant,
      _ => cs.primary,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      child: Row(
        children: [
          if (run.isActive)
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: statusColor,
              ),
            )
          else
            Icon(Lucide.Bot, size: 14, color: statusColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '$title: ${SubagentRun.objectiveHead(run.objective)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            run.status,
            style: TextStyle(
              fontSize: 11,
              color: statusColor,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}
