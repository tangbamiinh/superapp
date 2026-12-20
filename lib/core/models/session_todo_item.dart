enum SessionTodoStatus {
  pending('pending'),
  inProgress('in_progress'),
  done('done');

  const SessionTodoStatus(this.wireName);

  final String wireName;

  static SessionTodoStatus fromWire(Object? value) {
    final text = value?.toString().trim().toLowerCase() ?? '';
    for (final status in SessionTodoStatus.values) {
      if (status.wireName == text || status.name.toLowerCase() == text) {
        return status;
      }
    }
    return SessionTodoStatus.pending;
  }
}

/// One item in a conversation's live to-do list.
///
/// The assistant writes through the `session_todo` local tool and the user
/// edits through the in-app panel. Both sides write the same
/// `extension_entity_rows` row, so a Drift watch stream keeps every open view
/// in sync.
class SessionTodoItem {
  const SessionTodoItem({
    required this.id,
    required this.title,
    required this.status,
    this.note = '',
    this.createdBy = SessionTodoAuthor.assistant,
    this.updatedBy = SessionTodoAuthor.assistant,
    this.acknowledgedByAssistant = false,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final SessionTodoStatus status;
  final String note;
  final String createdBy;
  final String updatedBy;

  /// True after an assistant tool call listed this item. User-added items
  /// survive an assistant list that omits them only until that first listing.
  final bool acknowledgedByAssistant;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isDone => status == SessionTodoStatus.done;

  bool get isInProgress => status == SessionTodoStatus.inProgress;

  SessionTodoItem copyWith({
    String? title,
    SessionTodoStatus? status,
    String? note,
    String? updatedBy,
    bool? acknowledgedByAssistant,
    DateTime? updatedAt,
  }) {
    return SessionTodoItem(
      id: id,
      title: title ?? this.title,
      status: status ?? this.status,
      note: note ?? this.note,
      createdBy: createdBy,
      updatedBy: updatedBy ?? this.updatedBy,
      acknowledgedByAssistant:
          acknowledgedByAssistant ?? this.acknowledgedByAssistant,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'title': title,
    'status': status.wireName,
    'note': note,
    'createdBy': createdBy,
    'updatedBy': updatedBy,
    'acknowledgedByAssistant': acknowledgedByAssistant,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  static SessionTodoItem fromJson(String id, Map<String, dynamic> json) {
    final title = (json['title'] ?? '').toString().trim();
    final createdBy = _author(json['createdBy']);
    return SessionTodoItem(
      id: id,
      title: title,
      status: SessionTodoStatus.fromWire(json['status']),
      note: (json['note'] ?? '').toString().trim(),
      createdBy: createdBy,
      updatedBy: _author(json['updatedBy'] ?? createdBy),
      acknowledgedByAssistant: json['acknowledgedByAssistant'] == true,
      createdAt: _time(json['createdAt']),
      updatedAt: _time(json['updatedAt']),
    );
  }

  static String _author(Object? value) =>
      value?.toString() == SessionTodoAuthor.user
      ? SessionTodoAuthor.user
      : SessionTodoAuthor.assistant;

  static DateTime _time(Object? value) {
    if (value is String && value.isNotEmpty) {
      final parsed = DateTime.tryParse(value);
      if (parsed != null) return parsed.toUtc();
    }
    return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }
}

abstract final class SessionTodoAuthor {
  static const String assistant = 'assistant';
  static const String user = 'user';
}
