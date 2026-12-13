import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'package:tomapp/services/binance_api_service.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';

/// **仅 debug**：用 App 自己的网络栈（`http` 包 + 系统 DNS）实测 fapi 可达性，
/// 结果只打 logcat（tag 前缀 `[RuleR] probe`），不发通知、不写存储。
///
/// 存在的理由：开发机连不上 `fapi.binance.com`（TLS 全超时），只有设备能验证
/// 「这个 App 在这台手机上到底能不能拉到数据」——而 `adb shell curl` 成功
/// 只说明设备的网络栈通，不说明 Dart 的 `HttpClient`（可能受 App 级代理、
/// 证书校验、DNS 解析路径影响）也通。
///
/// 在 `_deferredInit()` 里 `kDebugMode` 时自动跑一次。
class RuleRNetworkProbe {
  const RuleRNetworkProbe._();

  static Future<void> run() async {
    final base = BinanceApiService.currentBaseUrl;
    debugPrint('[RuleR] probe ==== 开始 baseUrl=$base ====');

    // 1) DNS：系统解析器。设备跑 fake-ip 代理时会拿到 198.18.x.x。
    final dnsWatch = Stopwatch()..start();
    try {
      final addrs = await InternetAddress.lookup('fapi.binance.com')
          .timeout(const Duration(seconds: 10));
      debugPrint('[RuleR] probe dns ok: '
          '${addrs.map((a) => '${a.address}/${a.type.name}').join(', ')} '
          '(${dnsWatch.elapsedMilliseconds}ms)');
    } catch (e) {
      debugPrint('[RuleR] probe dns FAIL: $e (${dnsWatch.elapsedMilliseconds}ms)');
    }

    // 2) 裸 GET /fapi/v1/ping：DNS→TCP→TLS→HTTP 全链路（http 包内部完成握手）
    final pingWatch = Stopwatch()..start();
    final client = http.Client();
    try {
      final r = await client
          .get(Uri.parse('$base/fapi/v1/ping'))
          .timeout(const Duration(seconds: 15));
      debugPrint('[RuleR] probe ping status=${r.statusCode} '
          'bytes=${r.bodyBytes.length} body="${r.body.trim()}" '
          'elapsed=${pingWatch.elapsedMilliseconds}ms');
    } on TimeoutException catch (e) {
      debugPrint('[RuleR] probe ping TIMEOUT ${pingWatch.elapsedMilliseconds}ms: $e');
    } on HandshakeException catch (e) {
      debugPrint('[RuleR] probe ping TLS FAIL ${pingWatch.elapsedMilliseconds}ms: $e');
    } catch (e) {
      debugPrint('[RuleR] probe ping FAIL ${pingWatch.elapsedMilliseconds}ms: '
          '${e.runtimeType}: $e');
    } finally {
      client.close();
    }

    // 3) 生产数据源：exchangeInfo（宇宙 + tickSize）
    final source = FapiRuleRDataSource();
    final exWatch = Stopwatch()..start();
    try {
      final filters = await source.fetchExchangeInfo();
      debugPrint('[RuleR] probe exchangeInfo ok: '
          'usdtPerpetual=${filters.length} '
          'btcTickSize=${filters['BTCUSDT']?.tickSize} '
          '(${exWatch.elapsedMilliseconds}ms)');
    } catch (e) {
      debugPrint('[RuleR] probe exchangeInfo FAIL ${exWatch.elapsedMilliseconds}ms: '
          '${e.runtimeType}: $e');
    }

    // 4) 生产数据源：4h klines（规则 R 精算用的同一个方法）
    final kWatch = Stopwatch()..start();
    try {
      final bars = await source.fetch4hKlines('BTCUSDT', limit: 2);
      final lastClose = bars.isEmpty ? 'n/a' : '${bars.last.close}';
      final lastOpen =
          bars.isEmpty ? 'n/a' : bars.last.openTimeUtc.toIso8601String();
      debugPrint('[RuleR] probe klines ok: bars=${bars.length} '
          'lastClose=$lastClose lastOpenUtc=$lastOpen '
          '(${kWatch.elapsedMilliseconds}ms)');
    } catch (e) {
      debugPrint('[RuleR] probe klines FAIL ${kWatch.elapsedMilliseconds}ms: '
          '${e.runtimeType}: $e');
    }

    source.dispose();
    debugPrint('[RuleR] probe ==== 结束 ====');
  }
}
