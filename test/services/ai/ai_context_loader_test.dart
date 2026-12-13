import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/models/funding_rate.dart';
import 'package:tomapp/services/ai/ai_context_loader.dart';

import 'ai_test_fixtures.dart';

/// 构造币安 kline 原始数组：[openTime, o, h, l, c, v, closeTime, ...]
List<dynamic> _bar(DateTime openTime, double close, {double volume = 12000}) {
  return <dynamic>[
    openTime.millisecondsSinceEpoch,
    '${close - 1}',
    '${close + 2}',
    '${close - 3}',
    '$close',
    '$volume',
    openTime.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
    '0',
    1,
    '0',
    '0',
    '0',
  ];
}

void main() {
  final now = DateTime.utc(2026, 12, 13, 9, 0);

  group('ReboundAiContextLoader', () {
    test('只取已收盘 K 线，且只喂最近 40 根', () async {
      // 70 根已收盘 + 1 根正在走（开盘时间在 now 之前 5 分钟，尚未收盘）
      final raws = <List<dynamic>>[];
      for (var i = 0; i < 70; i++) {
        final open = now.subtract(Duration(minutes: 15 * (70 - i)));
        raws.add(_bar(open, 3000.0 + i));
      }
      final formingOpen = now.subtract(const Duration(minutes: 5));
      raws.add(_bar(formingOpen, 9999.0));

      final loader = ReboundAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            raws,
        fundingFetcher: (symbol) async => null,
        clock: () => now,
      );

      final ctx = await loader.load(buildTestSignal(timestamp: now));

      expect(ctx.bars.length, 40);
      // 正在走的那根被过滤掉：既不在末尾，也不用它的价格
      expect(
        ctx.bars.any((b) => b.close == 9999.0),
        isFalse,
      );
      // 最后一根是倒数第二根已收盘 K 线（open = now - 15m）
      expect(
        ctx.bars.last.openTimeMs,
        now.subtract(const Duration(minutes: 15)).millisecondsSinceEpoch,
      );
    });

    test('已收盘 K 线不足 40 根：不抛错，返回无 K 线的降级上下文', () async {
      final raws = List.generate(
        30,
        (i) => _bar(now.subtract(Duration(minutes: 15 * (30 - i))), 3000.0 + i),
      );
      final loader = ReboundAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            raws,
        fundingFetcher: (symbol) async => null,
        clock: () => now,
      );

      final ctx = await loader.load(buildTestSignal(timestamp: now));
      // 信号自身数值仍在（本地摘要可用），但不喂半截 K 线、不算半截指标
      expect(ctx.bars, isEmpty);
      expect(ctx.metrics['score'], 68);
      expect(ctx.metrics.containsKey('rsi'), isFalse);
      expect(ctx.metrics.containsKey('atr'), isFalse);
    });

    test('指标与资金费率进入 metrics', () async {
      final raws = List.generate(
        70,
        (i) => _bar(
          now.subtract(Duration(minutes: 15 * (70 - i))),
          3000.0 + i * 2,
          volume: i == 69 ? 40000 : 10000,
        ),
      );
      final loader = ReboundAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            raws,
        fundingFetcher: (symbol) async => FundingRate(
          symbol: 'ETHUSDT',
          fundingRate: 0.00031,
          markPrice: 3100,
          indexPrice: 3100,
          estimatedSettleTime:
              now.add(const Duration(hours: 5)).millisecondsSinceEpoch.toDouble(),
          fundingTime: 0,
        ),
        clock: () => now,
      );

      final ctx = await loader.load(buildTestSignal(timestamp: now));

      expect(ctx.metrics['fundingRate'], closeTo(0.00031, 1e-9));
      expect(ctx.metrics['fundingHoursToNext'], closeTo(5.0, 0.2));
      expect(ctx.metrics.containsKey('rsi'), isTrue);
      expect(ctx.metrics.containsKey('atr'), isTrue);
      // 最后一根放量 → 量比明显大于 1
      expect(ctx.metrics['volumeRatio'], greaterThan(2));
      expect(ctx.metrics['score'], 68);
      expect(ctx.meta['confluence'], contains('RSI 超卖拐头'));
    });

    test('资金费率取不到不影响解读', () async {
      final raws = List.generate(
        70,
        (i) => _bar(now.subtract(Duration(minutes: 15 * (70 - i))), 3000.0 + i),
      );
      final loader = ReboundAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            raws,
        fundingFetcher: (symbol) async => throw Exception('boom'),
        clock: () => now,
      );

      final ctx = await loader.load(buildTestSignal(timestamp: now));
      expect(ctx.metrics.containsKey('fundingRate'), isFalse);
      expect(ctx.bars.length, 40);
    });

    test('cacheKey 稳定且包含周期与 K 线时间', () async {
      final raws = List.generate(
        70,
        (i) => _bar(now.subtract(Duration(minutes: 15 * (70 - i))), 3000.0 + i),
      );
      final loader = ReboundAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            raws,
        fundingFetcher: (symbol) async => null,
        clock: () => now,
      );

      final a = await loader.load(buildTestSignal(timestamp: now));
      final b = await loader.load(buildTestSignal(timestamp: now));
      expect(a.cacheKey, b.cacheKey);
      expect(a.cacheKey, contains('rebound|ETHUSDT|15m'));
      expect(ReboundAiContextLoader.timeframeMs('15m'), 900000);
      expect(ReboundAiContextLoader.timeframeMs('4h'), 14400000);
    });
  });
}
