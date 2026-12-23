import 'package:Kelivo/core/models/compression_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/compress_context_options.dart';

void main() {
  test(
    'explicit gateway context limits exclude rate limits and invalid arguments',
    () {
      for (final error in [
        'Range of input length should be [1, 32768]',
        'Your request exceeded model token limit: 32768 (requested: 41000)',
        "This model's maximum prompt length is 32,768 but the request contains 41000 tokens",
        'request (41000 tokens) exceeds the available context size (32768 tokens)',
        'prompt is too long: 41000 tokens > 32768 maximum',
        'Input length must be less than 32768',
      ]) {
        expect(isContextLengthError(error), isTrue, reason: error);
        expect(reportedContextLimit(error), 32768, reason: error);
      }
      for (final error in [
        'HTTP 429: too many tokens',
        'ThrottlingException: Too many tokens, please wait',
        'HTTP 422: unsupported parameter',
        'HTTP 403: unauthorized',
        'SocketException: connection reset',
      ]) {
        expect(isCompressionCapacityError(error), isFalse);
        expect(canProbeCompressionSize(error), isFalse);
        expect(reportedContextLimit(error), isNull);
      }
    },
  );
  test(
    'context budget defaults to 128k, round trips, and rejects negative values',
    () {
      final defaults = CompressionConfig.fromJson({});
      expect(defaults.contextBudgetTokens, 128000);
      expect(defaults.toJson()['contextBudgetTokens'], 128000);
      final custom = defaults.withOverrides({'contextBudgetTokens': 64000});
      expect(custom.contextBudgetTokens, 64000);
      expect(
        CompressionConfig.fromJson(custom.toJson()).contextBudgetTokens,
        64000,
      );
      expect(
        CompressionConfig.conversationValues({'contextBudgetTokens': 64000}),
        {'contextBudgetTokens': 64000},
      );
      expect(
        defaults.forConversation({
          'contextBudgetTokens': 0,
        }).contextBudgetTokens,
        0,
      );
      expect(
        () => CompressionConfig.fromJson({'contextBudgetTokens': -1}),
        throwsFormatException,
      );
    },
  );

  test('context budget caps the automatic compression trigger', () {
    final large = CompressionConfig();
    final largeWindow = const CompressionInputBudget(
      window: 1048576,
      output: 4096,
    );
    expect(largeWindow.triggerTokens(large), 128000);
    expect(largeWindow.target(large), 96000);
    expect(largeWindow.shouldTrigger(127999, large), isFalse);
    expect(largeWindow.shouldTrigger(128000, large), isTrue);

    final smallWindow = const CompressionInputBudget(
      window: 10000,
      output: 1500,
    );
    expect(smallWindow.triggerTokens(large), 6400);
    expect(smallWindow.shouldTrigger(6399, large), isFalse);
    expect(smallWindow.shouldTrigger(6400, large), isTrue);

    final disabled = large.withOverrides({'contextBudgetTokens': 0});
    expect(
      largeWindow.triggerTokens(disabled),
      closeTo(largeWindow.input * large.triggerInputRatio, .001),
    );
    final custom = large.withOverrides({'contextBudgetTokens': 64000});
    expect(largeWindow.triggerTokens(custom), 64000);
    expect(largeWindow.target(custom), 48000);
  });

  test('consumed tool references default on and explicit off persists', () {
    expect(const CompressionConfig().replaceConsumedTools, isTrue);
    expect(CompressionConfig.fromJson({}).replaceConsumedTools, isTrue);
    final off = CompressionConfig.fromJson({'replaceConsumedTools': false});
    expect(off.replaceConsumedTools, isFalse);
    expect(off.toJson()['replaceConsumedTools'], isFalse);
    expect(
      CompressionConfig.fromJson(off.toJson()).replaceConsumedTools,
      isFalse,
    );
  });

  test(
    'optional context sources default off and retain explicit saved choices',
    () {
      final empty = CompressionConfig.fromJson({});
      const keys = [
        'includeReference',
        'includeInstructionInjections',
        'summaryInWorldBookScan',
      ];
      final saved = {for (final key in keys) key: true};
      expect(CompressionConfig.conversationValues(saved), saved);
      final enabled = CompressionConfig.fromJson(saved);
      final disabled = enabled.forConversation({
        for (final key in keys) key: false,
      });
      for (final key in keys) {
        expect(const CompressionConfig().toJson()[key], false);
        expect(empty.toJson()[key], false);
        expect(enabled.forConversation({}).toJson()[key], true);
        expect(
          CompressionConfig.fromJson(enabled.toJson()).toJson()[key],
          true,
        );
        expect(disabled.toJson()[key], false);
      }
    },
  );

  test(
    'request timeout inherits, round trips, and clears to mode defaults',
    () {
      const defaults = CompressionConfig(requestTimeoutMinutes: 10);
      expect(const CompressionConfig().requestTimeout, isNull);
      expect(
        defaults.withOverrides({}).requestTimeout,
        const Duration(minutes: 10),
      );
      final override = defaults.withOverrides({'requestTimeoutMinutes': 1.5});
      final restored = CompressionConfig.fromJson(override.toJson());
      expect(restored.requestTimeout, const Duration(seconds: 90));
      expect(
        restored.withOverrides({'requestTimeoutMinutes': null}).requestTimeout,
        isNull,
      );
    },
  );

  test('request timeout rejects nonpositive and nonfinite values', () {
    for (final value in [0, -1, double.nan, double.infinity, 1e308]) {
      expect(
        () => CompressionConfig.fromJson({'requestTimeoutMinutes': value}),
        throwsFormatException,
      );
    }
  });

  test('retired numeric settings do not affect current defaults', () {
    final config = CompressionConfig.fromJson({
      'summaryTokens': -1,
      'maxOutputTokens': 0,
      'planningWindow': 16,
      'targetInputRatio': 3,
      'nativeTriggerInputRatio': .2,
    });
    expect(config.toJson(), const CompressionConfig().toJson());
    expect(config.mode, AutoCompressionMode.notify);
    expect(config.confirmMultipleRequests, isFalse);
    expect(
      CompressionConfig.conversationValues({
        'mode': 'notify',
        'keepRecentUserTurns': 0,
        'nativeEnabled': true,
      }),
      {'nativeEnabled': true},
    );
    expect(CompressionConfig.conversationValues({'mode': 'off'}), {
      'mode': 'off',
    });
  });
}
