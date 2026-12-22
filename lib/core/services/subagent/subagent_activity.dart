/// Process-wide cancellation hooks for active helper runs.
///
/// A helper runs inside the lead's tool call, so stopping the lead generation
/// normally reaches it through [ToolCallCancellation]. This registry covers
/// explicit cleanup paths, such as deleting an assistant, that only know the
/// conversation ids.
abstract final class SubagentActivity {
  static final Map<String, Set<void Function()>> _cancellers = {};

  static void register(String conversationId, void Function() cancel) {
    if (conversationId.isEmpty) return;
    _cancellers
        .putIfAbsent(conversationId, () => <void Function()>{})
        .add(cancel);
  }

  static void unregister(String conversationId, void Function() cancel) {
    final set = _cancellers[conversationId];
    if (set == null) return;
    set.remove(cancel);
    if (set.isEmpty) _cancellers.remove(conversationId);
  }

  static void cancelForConversation(String conversationId) {
    final listeners = _cancellers[conversationId];
    if (listeners == null || listeners.isEmpty) return;
    for (final cancel in List<void Function()>.of(listeners)) {
      cancel();
    }
  }

  static void cancelForConversations(Iterable<String> conversationIds) {
    for (final id in conversationIds.toSet()) {
      cancelForConversation(id);
    }
  }
}
