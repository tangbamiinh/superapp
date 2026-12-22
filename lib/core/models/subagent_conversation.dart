import 'conversation.dart';

/// Extras keys that mark a helper (subagent) conversation.
///
/// A helper conversation is a normal conversation row with these keys in its
/// extras. The sidebar, search, and exports treat it as hidden, while the
/// transcript stays readable by id.
abstract final class SubagentConversation {
  static const String parentIdKey = 'subagent.parent_id';
  static const String statusKey = 'subagent.status';
  static const String modelProviderKey = 'subagent.model_provider';
  static const String modelIdKey = 'subagent.model_id';
  static const String callIdKey = 'subagent.call_id';
  static const String errorKey = 'subagent.error';
  static const String toolCallsKey = 'subagent.tool_calls';
  static const String elapsedMsKey = 'subagent.elapsed_ms';
  static const String unknownOutcomeKey = 'subagent.outcome_unknown';

  static String? parentId(Map<String, dynamic>? extras) {
    final value = extras?[parentIdKey];
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static bool isHidden(Conversation conversation) =>
      parentId(conversation.extras) != null;

  static bool isHiddenExtras(Map<String, dynamic>? extras) =>
      parentId(extras) != null;
}
