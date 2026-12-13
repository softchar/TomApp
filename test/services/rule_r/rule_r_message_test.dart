import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/rule_r/rule_r_debug_sample.dart';
import 'package:tomapp/services/rule_r/rule_r_message.dart';

/// 通知文案单测：逐字对照 `research/pump-rule-final.md` 第 7.1 节的模板。
void main() {
  group('规则 R 通知文案（PIEVERSE 样例，逐字对照模板）', () {
    final obs = RuleRDebugSample.observation(
      pushedAt: DateTime.utc(2026, 11, 22, 12, 1, 30),
      tickSize: 0.0001,
    );
    final body = RuleRMessage.buildBody(obs);

    test('标题包含「不是买入信号」', () {
      expect(RuleRMessage.title, '【观察提醒 · 不是买入信号】');
      expect(RuleRMessage.title.contains('不是买入信号'), isTrue);
    });

    test('正文包含「不是买入信号」（正文独立可读）', () {
      expect(body.contains('不是买入信号'), isTrue);
    });

    test('第 1 行：观察提醒表头', () {
      expect(body.split('\n').first, '【观察提醒 · 不是买入信号】');
    });

    test('第 2 行：SYMBOL + 事件时间（UTC+8，yyyy-MM-dd HH:mm）', () {
      expect(
        body.split('\n')[1],
        'PIEVERSEUSDT   2026-11-22 16:00',
        reason: '事件根 open 2026-11-22 08:00 UTC → 北京 16:00',
      );
    });

    test('第 3 行：异动四项', () {
      expect(
        body.split('\n')[2],
        '异动：4h +12.91% ｜ 量比 6.65 ｜ 前 20 根 +8.24% ｜ 日成交额 0.62 亿',
      );
    });

    test('第 4 行：参考入场 / 灾难止损 / 48h 目标', () {
      expect(
        body.split('\n')[3],
        '参考入场 4.3115 ｜ 灾难止损 3.5785（−17%）｜ '
        '48h 目标 4.7858（+11%，48h 内触及概率约 50%）',
      );
    });

    test('第 5 行：未验证优势的免责声明（不得删改）', () {
      expect(
        body.split('\n')[4],
        '⚠ 没有验证过的优势：同类事件扣费后均值 +4.9%/笔，但中位 +0.4%、'
        '胜率 51%，最坏 −36%；48h 到期无条件平。'
        '本提醒只用于收敛注意力，不构成方向与仓位建议。',
      );
    });

    test('正文只有 5 行，不夹带任何方向/仓位建议', () {
      final lines = body.split('\n');
      expect(lines.length, 5);
      expect(body.contains('买入'), isTrue); // 只出现在「不是买入信号」里
      expect(body.contains('仓位'), isTrue); // 只出现在「不构成方向与仓位建议」里
    });
  });

  group('价格 / 数值格式化', () {
    test('tickSize 决定小数位：0.0001 → 4 位，0.01 → 2 位，1 → 0 位', () {
      expect(RuleRMessage.formatPrice(4.3115, tickSize: 0.0001), '4.3115');
      expect(RuleRMessage.formatPrice(4.3115, tickSize: 0.01), '4.31');
      expect(RuleRMessage.formatPrice(62345.6, tickSize: 1), '62346');
      expect(RuleRMessage.formatPrice(0.00001234, tickSize: 0.00000001),
          '0.00001234');
    });

    test('tickSize 缺失时按价量级自适应（不固定 4 位）', () {
      // 兜底表已统一到 PriceFormatter（比旧表多一档：≥10 取 3 位，
      // 且 0.01–1 取 6 位而不是 5 位——低价比特币的 tick 常在第 6 位）。
      expect(RuleRMessage.decimalsForTickSize(0, 62345.6), 2);
      expect(RuleRMessage.decimalsForTickSize(0, 42.5), 3);
      expect(RuleRMessage.decimalsForTickSize(0, 4.3115), 4);
      expect(RuleRMessage.decimalsForTickSize(0, 0.1234), 6);
      expect(RuleRMessage.decimalsForTickSize(0, 0.00001234), 8);
    });

    test('百分比带符号、两位小数；成交额换算成亿', () {
      expect(RuleRMessage.formatPct(12.91), '+12.91%');
      expect(RuleRMessage.formatPct(8.0), '+8.00%');
      expect(RuleRMessage.formatPct(-3.5), '−3.50%');
      expect(RuleRMessage.formatYi(62000000), '0.62');
      expect(RuleRMessage.formatYi(499000000), '4.99');
    });

    test('事件时间按 UTC+8 且格式 yyyy-MM-dd HH:mm（跨日正确）', () {
      expect(
        RuleRMessage.formatEventTimeUtc8(DateTime.utc(2026, 11, 22, 20)),
        '2026-11-23 04:00',
      );
      expect(
        RuleRMessage.formatEventTimeUtc8(DateTime.utc(2026, 1, 2, 0, 5)),
        '2026-01-02 08:05',
      );
    });
  });
}
