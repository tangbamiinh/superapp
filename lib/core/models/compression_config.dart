import 'carried_original.dart';
import 'dart:convert';
import 'package:crypto/crypto.dart';

String contextTextReference(String messageId, int ordinal, String callId) =>
    'ctx_${sha256.convert(utf8.encode('$messageId:$ordinal:$callId')).toString().substring(0, 24)}';

enum AutoCompressionMode { off, notify, auto }

/// Resolved values. A conversation stores only its overrides; absence inherits
/// the current global value, including an explicit `off` override.
class CompressionConfig {
  const CompressionConfig({
    this.mode = AutoCompressionMode.notify,
    this.nativeEnabled = false,
    this.carryOriginals = const CarrySetting(),
    this.nativeCarryOriginals = const CarrySetting(),
    this.templateId = 'general',
    this.keepRecentUserTurns = 6,
    this.triggerInputRatio = .8,
    this.contextBudgetTokens = defaultContextBudgetTokens,
    this.confirmMultipleRequests = false,
    this.requestTimeoutMinutes,
    this.includeReference = false,
    this.includeInstructionInjections = false,
    this.replaceConsumedTools = false,
    this.summaryInWorldBookScan = false,
    this.providerId,
    this.modelId,
  });

  /// Automatic compression never waits for the model window to fill first.
  /// It starts when the estimated input reaches this ceiling. Zero disables
  /// the ceiling and restores the model-window trigger alone.
  static const int defaultContextBudgetTokens = 128000;
  static const conversationKind = 'conversationCompression';
  final AutoCompressionMode mode;
  final bool nativeEnabled;
  final bool confirmMultipleRequests;
  static const conversationKeys = {
    'mode',
    'templateId',
    'providerId',
    'modelId',
    'nativeEnabled',
    'carryOriginals',
    'nativeCarryOriginals',
    'includeReference',
    'includeInstructionInjections',
    'replaceConsumedTools',
    'summaryInWorldBookScan',
    'contextBudgetTokens',
  };

  static Map<String, dynamic> conversationValues(Map<String, dynamic> values) =>
      {
        for (final entry in values.entries)
          if (conversationKeys.contains(entry.key) &&
              !(entry.key == 'mode' && entry.value == 'notify'))
            entry.key: entry.value,
      };
  final CarrySetting carryOriginals;
  final CarrySetting nativeCarryOriginals;
  final String templateId;
  final int keepRecentUserTurns;
  final double triggerInputRatio;
  final int contextBudgetTokens;

  /// Per model invocation. Null preserves each compression mode's default.
  final num? requestTimeoutMinutes;
  Duration? get requestTimeout => requestTimeoutMinutes == null
      ? null
      : Duration(
          microseconds:
              (requestTimeoutMinutes! * Duration.microsecondsPerMinute).ceil(),
        );
  final bool includeReference;
  final bool includeInstructionInjections;
  final bool replaceConsumedTools;
  final bool summaryInWorldBookScan;
  final String? providerId;
  final String? modelId;

  CompressionConfig forConversation(
    Map<String, dynamic> values, {
    bool allowInheritedNative = true,
  }) => withOverrides({
    if (!allowInheritedNative) 'nativeEnabled': false,
    ...conversationValues(values),
  });

  CompressionConfig withOverrides(Map<String, dynamic> overrides) =>
      CompressionConfig.fromJson({...toJson(), ...overrides});

  Map<String, dynamic> toJson({bool includeMode = true}) => {
    if (includeMode) 'mode': mode.name,
    'confirmMultipleRequests': confirmMultipleRequests,
    'nativeEnabled': nativeEnabled,
    'carryOriginals': carryOriginals.toJson(),
    'nativeCarryOriginals': nativeCarryOriginals.toJson(),
    'templateId': templateId,
    'keepRecentUserTurns': keepRecentUserTurns,
    'triggerInputRatio': triggerInputRatio,
    'contextBudgetTokens': contextBudgetTokens,
    'requestTimeoutMinutes': requestTimeoutMinutes,
    'includeReference': includeReference,
    'includeInstructionInjections': includeInstructionInjections,
    'replaceConsumedTools': replaceConsumedTools,
    'summaryInWorldBookScan': summaryInWorldBookScan,
    'providerId': providerId,
    'modelId': modelId,
  };

  factory CompressionConfig.fromJson(Map<String, dynamic> json) {
    final config = CompressionConfig(
      mode: AutoCompressionMode.values.byName(
        json['mode'] as String? ?? 'notify',
      ),
      nativeEnabled: json['nativeEnabled'] == true,
      carryOriginals: CarrySetting.fromJson(json['carryOriginals']),
      nativeCarryOriginals: CarrySetting.fromJson(json['nativeCarryOriginals']),
      confirmMultipleRequests: json['confirmMultipleRequests'] == true,
      templateId: json['templateId'] as String? ?? 'general',
      keepRecentUserTurns: json['keepRecentUserTurns'] as int? ?? 6,
      triggerInputRatio: (json['triggerInputRatio'] as num? ?? .8).toDouble(),
      contextBudgetTokens:
          (json['contextBudgetTokens'] as num?)?.toInt() ??
          defaultContextBudgetTokens,
      requestTimeoutMinutes: json['requestTimeoutMinutes'] as num?,
      includeReference: json['includeReference'] as bool? ?? false,
      includeInstructionInjections:
          json['includeInstructionInjections'] as bool? ?? false,
      replaceConsumedTools: json['replaceConsumedTools'] as bool? ?? false,
      summaryInWorldBookScan: json['summaryInWorldBookScan'] as bool? ?? false,
      providerId: json['providerId'] as String?,
      modelId: json['modelId'] as String?,
    );
    if (config.templateId.isEmpty ||
        config.keepRecentUserTurns < 0 ||
        config.keepRecentUserTurns > 10000 ||
        !config.triggerInputRatio.isFinite ||
        config.triggerInputRatio <= 0 ||
        config.triggerInputRatio >= 1 ||
        config.contextBudgetTokens < 0 ||
        (config.requestTimeoutMinutes != null &&
            (!config.requestTimeoutMinutes!.isFinite ||
                config.requestTimeoutMinutes! <= 0 ||
                !(config.requestTimeoutMinutes! *
                        Duration.microsecondsPerMinute)
                    .isFinite)) ||
        (config.providerId == null) != (config.modelId == null)) {
      throw const FormatException('Invalid compression settings');
    }
    return config;
  }
}

class CompressionTemplate {
  const CompressionTemplate({
    required this.id,
    required this.name,
    required this.prompt,
    this.scene = 'general',
    this.outputLanguage = 'conversation',
    this.builtIn = false,
  });
  static const entityKind = 'compressionTemplate';
  final String id;
  final String name;
  final String prompt;
  final String scene;

  /// `conversation`, `legacy` (UI locale), or an explicitly selected language.
  final String outputLanguage;
  final bool builtIn;

  Map<String, dynamic> toJson() => {
    'formatVersion': 1,
    'id': id,
    'name': name,
    'prompt': prompt,
    'scene': scene,
    'outputLanguage': outputLanguage,
  };

  factory CompressionTemplate.fromJson(
    Map<String, dynamic> json, {
    bool builtIn = false,
  }) {
    if (json['formatVersion'] != 1 ||
        json['name'] is! String ||
        (json['name'] as String).trim().isEmpty ||
        json['prompt'] is! String ||
        (json['prompt'] as String).trim().isEmpty ||
        (json['prompt'] as String).length > 200000) {
      throw const FormatException('Invalid compression template');
    }
    return CompressionTemplate(
      id: json['id'] as String,
      name: json['name'] as String,
      prompt: json['prompt'] as String,
      scene: json['scene'] as String? ?? 'general',
      outputLanguage: json['outputLanguage'] as String? ?? 'conversation',
      builtIn: builtIn,
    );
  }
}

class CompressionRecipe {
  const CompressionRecipe({
    required this.id,
    required this.name,
    required this.template,
    required this.settings,
    this.focus = '',
  });
  static const entityKind = 'compressionRecipe';
  final String id;
  final String name;
  final CompressionTemplate template;
  final CompressionConfig settings;
  final String focus;
  Map<String, dynamic> toJson() => {
    'formatVersion': 1,
    'id': id,
    'name': name,
    'template': template.toJson(),
    'settings': settings.toJson(includeMode: false),
    'focus': focus,
  };

  factory CompressionRecipe.fromJson(Map<String, dynamic> json) {
    if (json['formatVersion'] != 1 || (json['name'] as String).trim().isEmpty) {
      throw const FormatException('Invalid compression recipe');
    }
    return CompressionRecipe(
      id: json['id'] as String,
      name: json['name'] as String,
      template: CompressionTemplate.fromJson(
        Map<String, dynamic>.from(json['template'] as Map),
      ),
      settings: CompressionConfig.fromJson({
        ...Map<String, dynamic>.from(json['settings'] as Map),
        'mode': 'off',
      }),
      focus: json['focus'] as String? ?? '',
    );
  }
}

class CompressionInputBudget {
  const CompressionInputBudget({required this.window, required this.output});
  final int window;
  final int output;
  int get input => (window - output - (window * .05).ceil()).clamp(0, window);

  /// The input threshold where compression starts. The model-window ratio and
  /// the explicit budget compete; the smaller one wins. A large model window
  /// must not let the transcript grow to hundreds of thousands of tokens.
  double triggerTokens(CompressionConfig config) {
    final byWindow = input * config.triggerInputRatio;
    final budget = config.contextBudgetTokens;
    return budget > 0 && budget < byWindow ? budget.toDouble() : byWindow;
  }

  int target(CompressionConfig config) => (triggerTokens(config) * .75).floor();
  bool shouldTrigger(int tokens, CompressionConfig config) =>
      input > 0 && tokens >= triggerTokens(config);
}
