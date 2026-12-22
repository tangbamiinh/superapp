import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../../../providers/settings_provider.dart';
import '../../chat_api_helpers.dart';

final _replayIdPattern = RegExp(r'^[0-9a-fA-F]{8,64}$');

/// Cost in millionths of the currency unit from an `x-vsr-cost` header.
int? parseRouterCostHeader(String? value) {
  if (value == null) return null;
  final amount = double.tryParse(value.trim());
  if (amount == null || amount.isNaN || amount.isInfinite || amount < 0) {
    return null;
  }
  return (amount * 1000000).round();
}

String routerCurrency(String? value) {
  final text = (value ?? '').trim().toUpperCase();
  return text.isEmpty ? 'USD' : text;
}

/// Settled cost of one router request, from the response header or a lookup.
///
/// Routers that settle the cost after streaming send an `x-vsr-replay-id`
/// header and no cost header. A lookup on `<baseUrl>/organization/requests/`
/// then returns the record with its amount. Providers without those headers
/// return null, and the caller keeps its price-based estimate.
Future<({int costMicros, String currency})?> routerCostFor(
  http.Client client,
  ProviderConfig config,
  String modelId, {
  String? replayId,
  String? headerCost,
  String? headerCurrency,
}) async {
  final headerMicros = parseRouterCostHeader(headerCost);
  if (headerMicros != null) {
    return (costMicros: headerMicros, currency: routerCurrency(headerCurrency));
  }
  if (replayId == null || !_replayIdPattern.hasMatch(replayId.trim())) {
    return null;
  }
  final base = config.baseUrl.endsWith('/')
      ? config.baseUrl.substring(0, config.baseUrl.length - 1)
      : config.baseUrl;
  final uri = Uri.tryParse('$base/organization/requests/${replayId.trim()}');
  if (uri == null) return null;
  try {
    final response = await client
        .get(
          uri,
          headers: <String, String>{
            'Authorization': 'Bearer ${apiKeyForRequest(config, modelId)}',
            'Accept': 'application/json',
          },
        )
        .timeout(const Duration(seconds: 3));
    if (response.statusCode != 200) return null;
    final data = jsonDecode(response.body);
    if (data is! Map) return null;
    final amount = data['amount'];
    if (amount is! Map) return null;
    final value = amount['value'];
    final parsed = value is num ? value.toDouble() : double.tryParse('$value');
    if (parsed == null || parsed.isNaN || parsed.isInfinite || parsed < 0) {
      return null;
    }
    return (
      costMicros: (parsed * 1000000).round(),
      currency: routerCurrency('${amount['currency'] ?? 'usd'}'),
    );
  } catch (_) {
    return null;
  }
}
