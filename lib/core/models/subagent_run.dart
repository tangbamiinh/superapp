import '../database/extension_entity_store.dart';

/// One helper run shown as a live status row on the lead conversation.
///
/// The row lives in `extension_entity_rows` with kind
/// [ExtensionEntityStore.kindSubagent], `ownerId` set to the lead conversation,
/// and payload `{parentConversationId, callId, objective, status, startedAt}`.
class SubagentRun {
  const SubagentRun({
    required this.rowId,
    required this.parentConversationId,
    required this.callId,
    required this.objective,
    required this.status,
    required this.startedAt,
    this.childConversationId,
    this.error,
    this.toolCalls,
    this.elapsedMs,
    this.unknownOutcome = false,
    this.finishedAt,
  });

  final String rowId;
  final String parentConversationId;
  final String callId;
  final String objective;
  final String status;
  final DateTime startedAt;
  final String? childConversationId;
  final String? error;
  final int? toolCalls;
  final int? elapsedMs;
  final bool unknownOutcome;
  final DateTime? finishedAt;

  bool get isActive => status == 'running';

  bool get isDone => status == 'done';

  Map<String, dynamic> toPayload() => {
    'parentConversationId': parentConversationId,
    'callId': callId,
    'objective': objective,
    'status': status,
    'startedAt': startedAt.toUtc().toIso8601String(),
    if (childConversationId != null) 'childConversationId': childConversationId,
    if (error != null) 'error': error,
    if (toolCalls != null) 'toolCalls': toolCalls,
    if (elapsedMs != null) 'elapsedMs': elapsedMs,
    if (unknownOutcome) 'outcomeUnknown': true,
    if (finishedAt != null) 'finishedAt': finishedAt!.toUtc().toIso8601String(),
  };

  static String rowIdFor(String parentConversationId, String callId) =>
      '$parentConversationId::$callId';

  static String objectiveHead(String objective, {int maxChars = 60}) {
    final normalized = objective.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.length <= maxChars) return normalized;
    return '${normalized.substring(0, maxChars).trimRight()}…';
  }

  static SubagentRun? fromEntity(ExtensionEntity entity) {
    final payload = entity.payload;
    final parent = (payload['parentConversationId'] ?? entity.ownerId ?? '')
        .toString()
        .trim();
    if (parent.isEmpty) return null;
    final objective = (payload['objective'] ?? '').toString();
    final callId = (payload['callId'] ?? '').toString();
    return SubagentRun(
      rowId: entity.id,
      parentConversationId: parent,
      callId: callId,
      objective: objective,
      status: (payload['status'] ?? '').toString().trim().isEmpty
          ? 'failed'
          : payload['status'].toString(),
      startedAt: _time(payload['startedAt']) ?? entity.updatedAt,
      childConversationId: _optionalString(payload['childConversationId']),
      error: _optionalString(payload['error']),
      toolCalls: _optionalInt(payload['toolCalls']),
      elapsedMs: _optionalInt(payload['elapsedMs']),
      unknownOutcome: payload['outcomeUnknown'] == true,
      finishedAt: _time(payload['finishedAt']),
    );
  }

  static String? _optionalString(Object? value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }

  static int? _optionalInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  static DateTime? _time(Object? value) {
    if (value is! String || value.isEmpty) return null;
    return DateTime.tryParse(value)?.toUtc();
  }
}
