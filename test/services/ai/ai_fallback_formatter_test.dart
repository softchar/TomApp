import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/ai/ai_fallback_formatter.dart';
import 'package:tomapp/services/ai/ai_signal_context.dart';

import 'ai_test_fixtures.dart';

void main() {
  group('AiFallbackFormatter', () {
    test('反弹摘要包含核心数值与失效条件提示', () {
      final text = AiFallbackFormatter.format(buildTestContext());

      expect(text, contains('ETHUSDT 15m'));
      expect(text, contains('2.5×ATR'));
      expect(text, contains('62%'));
      expect(text, contains('68/100'));
      expect(text, contains('45/100'));
      // 失效条件必须出现（用户最需要的一句）
      expect(text, contains('3044.10'));
      expect(text, contains('跌破则反弹逻辑失效'));
      // 必须让用户知道这是降级内容
      expect(text, contains('未调用云端模型'));
    });

    test('缺资金费率时不渲染该段（不出现空标签）', () {
      final ctx = buildTestContext();
      final noFunding = AiSignalContext(
        symbol: ctx.symbol,
        timeframe: ctx.timeframe,
        kind: ctx.kind,
        barTimeUtc: ctx.barTimeUtc,
        metrics: Map.of(ctx.metrics)..remove('fundingRate'),
        meta: ctx.meta,
        bars: ctx.bars,
      );
      final text = AiFallbackFormatter.format(noFunding);
      expect(text, isNot(contains('资金费率')));
      // 但多空比仍在，市场结构段不该消失
      expect(text, contains('大户多空比'));
    });

    test('未知信号类型走通用分支且不抛', () {
      final text = AiFallbackFormatter.format(AiSignalContext(
        symbol: 'BTCUSDT',
        timeframe: '1h',
        kind: 'unknownKind',
        barTimeUtc: _epoch,
        metrics: const {'foo': 1.5},
      ));
      expect(text, contains('BTCUSDT'));
      expect(text, contains('foo=1.5'));
      expect(text, contains('未调用云端模型'));
    });

    test('metrics 为空也不抛', () {
      final text = AiFallbackFormatter.format(AiSignalContext(
        symbol: 'BTCUSDT',
        timeframe: '1h',
        kind: 'rebound',
        barTimeUtc: _epoch,
        metrics: const {},
      ));
      expect(text, contains('BTCUSDT'));
    });
  });
}

final DateTime _epoch = DateTime.utc(2026, 12, 13, 8, 0);
