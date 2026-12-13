import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/binance_api_service.dart';

/// 规则 R 的数据源抽象。
///
/// 只暴露规则 R 需要的三个 fapi 公开接口，便于单测注入假数据：
/// - `GET /fapi/v1/ticker/24hr`（全市场，1 次请求）
/// - `GET /fapi/v1/exchangeInfo`（每天缓存一次）
/// - `GET /fapi/v1/klines?interval=4h`（逐候选，1 次请求拿到指标 + 30 天成交额）
abstract class RuleRDataSource {
  /// 全市场 24h ticker（一次请求返回所有合约）。
  Future<List<RuleRTicker>> fetchTickers24h();

  /// USDT 本位、PERPETUAL、TRADING 的合约格式化信息（tickSize / pricePrecision）。
  Future<Map<String, RuleRSymbolFilter>> fetchExchangeInfo();

  /// 单个合约的 4h K 线（默认 182 根 ≈ 30 天 + 指标窗口 + 事件根 + 未收盘根）。
  ///
  /// [limit] 对应 fapi 的 weight：<=100 → 1，<=499 → 2。182 根 weight=2。
  Future<List<RuleRBar>> fetch4hKlines(String symbol, {int limit = 182});
}

/// fapi 实现。
///
/// 沿用项目现有写法：`http` 包 + [BinanceApiService.currentBaseUrl]（支持用户在
/// 「测试 API 连接」里配置的代理 baseUrl）+ 10 秒超时，不引入新的网络库。
class FapiRuleRDataSource implements RuleRDataSource {
  final http.Client _client;

  /// 单请求超时（与 [BinanceApiService] 保持一致）。
  final Duration timeout;

  FapiRuleRDataSource({http.Client? client, this.timeout = const Duration(seconds: 10)})
      : _client = client ?? http.Client();

  String get _baseUrl => BinanceApiService.currentBaseUrl;

  Future<http.Response> _get(String path, [Map<String, String>? query]) async {
    final uri = Uri.parse('$_baseUrl$path')
        .replace(queryParameters: query ?? const <String, String>{});
    return _client.get(uri).timeout(timeout);
  }

  @override
  Future<List<RuleRTicker>> fetchTickers24h() async {
    final response = await _get('/fapi/v1/ticker/24hr');
    if (response.statusCode != 200) {
      throw Exception('ticker/24hr 请求失败: HTTP ${response.statusCode}');
    }
    // 注意：全市场版本返回数组；带 symbol 参数时返回对象。
    // 这里只走全市场，但代理若把响应包成单对象也按单条处理，不抛异常。
    final body = response.body;
    if (body.trimLeft().startsWith('{')) {
      final json = jsonDecode(body) as Map<String, dynamic>;
      return [RuleRTicker.fromJson(json)];
    }
    final list = jsonDecode(body) as List<dynamic>;
    return list
        .whereType<Map>()
        .map((m) => RuleRTicker.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  @override
  Future<Map<String, RuleRSymbolFilter>> fetchExchangeInfo() async {
    final response = await _get('/fapi/v1/exchangeInfo');
    if (response.statusCode != 200) {
      throw Exception('exchangeInfo 请求失败: HTTP ${response.statusCode}');
    }
    final json = jsonDecode(response.body);
    if (json is! Map || json['symbols'] is! List) {
      throw Exception('exchangeInfo 返回格式异常');
    }

    final out = <String, RuleRSymbolFilter>{};
    for (final raw in (json['symbols'] as List)) {
      if (raw is! Map) continue;
      final item = Map<String, dynamic>.from(raw);

      // 宇宙：USDT 本位 + 永续 + 交易中
      final contractType = item['contractType'] as String? ?? '';
      final status = item['status'] as String? ?? '';
      final quoteAsset = item['quoteAsset'] as String? ?? '';
      if (contractType != 'PERPETUAL' || status != 'TRADING') continue;
      if (quoteAsset != 'USDT') continue;

      final symbol = item['symbol'] as String? ?? '';
      if (symbol.isEmpty) continue;

      var tickSize = '';
      if (item['filters'] is List) {
        for (final f in (item['filters'] as List)) {
          if (f is Map && f['filterType'] == 'PRICE_FILTER') {
            tickSize = '${f['tickSize'] ?? ''}';
            break;
          }
        }
      }
      final tickValue = double.tryParse(tickSize) ?? 0;

      out[symbol] = RuleRSymbolFilter(
        symbol: symbol,
        tickSize: tickSize,
        pricePrecision: (item['pricePrecision'] as num?)?.toInt() ?? 0,
        tickSizeValue: tickValue,
      );
    }
    if (kDebugMode) {
      debugPrint('[RuleR] exchangeInfo: USDT 永续可交易 ${out.length} 个');
    }
    return out;
  }

  @override
  Future<List<RuleRBar>> fetch4hKlines(String symbol, {int limit = 182}) async {
    final response = await _get('/fapi/v1/klines', {
      'symbol': symbol,
      'interval': '4h',
      'limit': '$limit',
    });
    if (response.statusCode != 200) {
      throw Exception('klines 请求失败: HTTP ${response.statusCode}');
    }
    final list = jsonDecode(response.body) as List<dynamic>;
    return list
        .whereType<List>()
        .map((raw) => RuleRBar.fromFapiKline(List<dynamic>.from(raw)))
        .toList();
  }

  void dispose() => _client.close();
}
