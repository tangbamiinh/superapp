import 'dart:async';

import 'package:flutter/foundation.dart';

import '../database/extension_entity_store.dart';
import '../models/subagent_run.dart';

/// Live helper status rows, one per subagent call, watched from
/// `extension_entity_rows`.
///
/// Rows are grouped by the lead conversation id, so the home page can show the
/// current chat's helpers without loading any transcript.
class SubagentRunProvider extends ChangeNotifier {
  SubagentRunProvider(this._store) {
    _subscription = _store
        .watchKind(ExtensionEntityStore.kindSubagent)
        .listen(
          _applySnapshot,
          onError: (Object error, StackTrace stack) {
            debugPrint('SubagentRunProvider watch failed: $error');
          },
        );
  }

  final ExtensionEntityStore _store;
  StreamSubscription<List<ExtensionEntity>>? _subscription;
  Map<String, List<SubagentRun>> _runsByParent =
      const <String, List<SubagentRun>>{};
  bool _loaded = false;

  bool get loaded => _loaded;

  Map<String, List<SubagentRun>> get runsByParent => _runsByParent;

  List<SubagentRun> runsFor(String conversationId) =>
      _runsByParent[conversationId] ?? const <SubagentRun>[];

  bool hasActive(String conversationId) =>
      runsFor(conversationId).any((run) => run.isActive);

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    super.dispose();
  }

  void _applySnapshot(List<ExtensionEntity> entities) {
    final grouped = <String, List<SubagentRun>>{};
    for (final entity in entities) {
      final run = SubagentRun.fromEntity(entity);
      if (run == null) continue;
      grouped
          .putIfAbsent(run.parentConversationId, () => <SubagentRun>[])
          .add(run);
    }
    for (final runs in grouped.values) {
      runs.sort((a, b) {
        final byStart = a.startedAt.compareTo(b.startedAt);
        return byStart != 0 ? byStart : a.rowId.compareTo(b.rowId);
      });
    }
    _runsByParent = grouped;
    _loaded = true;
    notifyListeners();
  }
}
