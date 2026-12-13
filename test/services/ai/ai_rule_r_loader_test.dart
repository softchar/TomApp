import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/ai/ai_rule_r_loader.dart';

import 'ai_test_fixtures.dart';

List<dynamic> _bar(DateTime openTime, double close, {double volume = 1000}) {
  return <dynamic>[
    openTime.millisecondsSinceEpoch,
    '${close - 0.02}',
    '${close + 0.05}',
    '${close - 0.06}',
    '$close',
    '$volume',
    openTime.add(const Duration(hours: 4)).millisecondsSinceEpoch,
    '0',
    1,
    '0',
    '0',
    '0',
  ];
}

void main() {
  // 事件根 04:00–08:00 UTC；当前时间 2026-12-13 12:00 UTC（已过 1 根）
  final now = DateTime.utc(2026, 12, 13, 12, 0);

  group('RuleRAiContextLoader', () {
    test('只用已收盘 4h 根，40 根窗口，事件后走势进指标', () async {
      final raws = <List<dynamic>>[];
      for (var i = 0; i < 80; i++) {
        final open = now.subtract(Duration(hours: 4 * (80 - i)));
        raws.add(_bar(open, 4.30 + i * 0.002));
      }
      // 正在走的那根（开盘 08:00，12:00 才收）——12:00 恰好收盘，故再加一根 12:00 开盘的
      raws.add(_bar(now, 999.0));

      final loader = RuleRAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async {
          expect(interval, '4h');
          return raws;
        },
        clock: () => now,
      );

      final ctx = await loader.load(buildTestObservation());

      expect(ctx.kind, 'ruleR');
      expect(ctx.timeframe, '4h');
      expect(ctx.bars.length, 40);
      expect(ctx.bars.any((b) => b.close == 999.0), isFalse);
      // 事件根收盘 08:00 → 之后已收 1 根（08:00–12:00）
      expect(ctx.metrics['barsSinceEvent'], 1);
      expect(ctx.metrics['entry'], 4.3115);
      expect(ctx.metrics['stopPrice'], 3.5785);
      expect(ctx.metrics['targetPrice'], 4.7858);
      expect(ctx.metrics['move'], closeTo(0.1291, 1e-9));
      expect(ctx.metrics['prior20'], closeTo(0.083, 1e-9));
      expect(ctx.metrics['liqUsdt'], 123000000);
      expect(ctx.meta['ruleRNote'], contains('观察提醒'));
      expect(ctx.cacheKey,
          'ruleR|RIVERUSDT|4h|${DateTime.utc(2026, 12, 13, 8).millisecondsSinceEpoch}');
    });

    test('K 线不足 40 根：返回无 K 线的降级上下文（不抛错）', () async {
      final raws = List.generate(
        20,
        (i) => _bar(now.subtract(Duration(hours: 4 * (20 - i))), 4.3 + i * 0.01),
      );
      final loader = RuleRAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            raws,
        clock: () => now,
      );
      final ctx = await loader.load(buildTestObservation());
      expect(ctx.bars, isEmpty);
      // 观察记录自身的数字与时间算术仍在
      expect(ctx.metrics['move'], closeTo(0.1291, 1e-9));
      expect(ctx.metrics['barsSinceEvent'], 1);
      expect(ctx.metrics.containsKey('lastClose'), isFalse);
    });

    test('行情请求失败：仍返回可读的降级上下文', () async {
      final loader = RuleRAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            throw Exception('offline'),
        clock: () => now,
      );
      final ctx = await loader.load(buildTestObservation());
      expect(ctx.bars, isEmpty);
      expect(ctx.metrics['entry'], 4.3115);
      expect(ctx.metrics['barsSinceEvent'], 1);
    });

    test('pctSinceEntry 用最近收盘 / 入场，不由模型计算', () async {
      final raws = List.generate(
        45,
        (i) => _bar(now.subtract(Duration(hours: 4 * (45 - i))), 4.3115),
      );
      final loader = RuleRAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            raws,
        clock: () => now,
      );
      final ctx = await loader.load(buildTestObservation());
      expect(ctx.metrics['pctSinceEntry'], closeTo(0.0, 1e-6));
      expect(ctx.metrics['lastClose'], 4.3115);
    });
  });
}
