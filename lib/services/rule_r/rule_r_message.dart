import 'package:tomapp/models/rule_r_observation.dart';

/// 规则 R 通知文案构造（纯函数，可单测）。
///
/// 文案与 `research/pump-rule-final.md` 第 7.1 节的模板逐字对齐，
/// 数字实时计算。**标题与正文都必须出现「不是买入信号」**，
/// 正文里的「没有验证过的优势」一段不得删改（这是这条规则唯一的诚实标签）。
class RuleRMessage {
  const RuleRMessage._();

  /// 通知标题。
  static const String title = '【观察提醒 · 不是买入信号】';

  /// 灾难止损比例（−17%）与目标比例（+11%），文案中是常量，与
  /// [RuleRDecision.stopFactor] / [RuleRDecision.targetFactor] 保持一致。
  static const String stopLabel = '（−17%）';
  static const String targetLabel = '（+11%，48h 内触及概率约 50%）';

  /// 构造通知正文（多行）。
  ///
  /// 第一行重复标题（模板的第一行），保证「正文里出现『不是买入信号』」；
  /// 其余三行逐字取模板，只替换数字。
  static String buildBody(RuleRObservation o) {
    final buffer = StringBuffer()
      ..writeln(title)
      ..writeln('${o.symbol}   ${formatEventTimeUtc8(o.barOpenTimeUtc)}')
      ..writeln(
        '异动：4h ${formatPct(o.movePct)} ｜ '
        '量比 ${o.volRatio.toStringAsFixed(2)} ｜ '
        '前 20 根 ${formatPct(o.prior20Pct)} ｜ '
        '日成交额 ${formatYi(o.liqUsdt)} 亿',
      )
      ..writeln(
        '参考入场 ${formatPrice(o.entry, tickSize: o.tickSize)} ｜ '
        '灾难止损 ${formatPrice(o.stop, tickSize: o.tickSize)}$stopLabel｜ '
        '48h 目标 ${formatPrice(o.target, tickSize: o.tickSize)}$targetLabel',
      )
      ..write(
        '⚠ 没有验证过的优势：同类事件扣费后均值 +4.9%/笔，但中位 +0.4%、'
        '胜率 51%，最坏 −36%；48h 到期无条件平。'
        '本提醒只用于收敛注意力，不构成方向与仓位建议。',
      );
    return buffer.toString();
  }

  /// 事件时间：事件根 **开盘时间** 换算成 UTC+8，格式 `yyyy-MM-dd HH:mm`。
  ///
  /// 与研究文档示例一致（PIEVERSE 事件根 open 2026-11-22 08:00 UTC
  /// → 展示为 2026-11-22 16:00）。
  static String formatEventTimeUtc8(DateTime barOpenTimeUtc) {
    final t = barOpenTimeUtc.toUtc().add(const Duration(hours: 8));
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} '
        '${two(t.hour)}:${two(t.minute)}';
  }

  /// 百分比数值 → `+12.91%`（保留两位小数，带符号）。
  static String formatPct(double value) {
    final sign = value >= 0 ? '+' : '−';
    return '$sign${value.abs().toStringAsFixed(2)}%';
  }

  /// 成交额（USDT）→ 亿，保留两位小数（0.62 亿）。
  static String formatYi(double usdt) {
    return (usdt / 100000000).toStringAsFixed(2);
  }

  /// 价格格式化：优先用 tickSize 决定小数位，其次按价量级自适应。
  ///
  /// 例：tickSize `0.0001` → 4 位（4.3115）；`0.01` → 2 位；`1` → 0 位。
  /// 未知 tickSize 时：≥1000 → 2 位，≥1 → 4 位，≥0.01 → 5 位，否则 8 位。
  static String formatPrice(double price, {double tickSize = 0}) {
    final decimals = decimalsForTickSize(tickSize, price);
    return price.toStringAsFixed(decimals);
  }

  /// 由 tickSize / 价格量级推导小数位数（0–10）。
  static int decimalsForTickSize(double tickSize, double price) {
    if (tickSize > 0) {
      // 用固定小数位再裁尾零，避免 1e-8 这类科学计数法
      // （`1e-8.toString()` == "1e-8"，直接数小数位会得到 0）。
      final text = tickSize.toStringAsFixed(10);
      final frac = text.split('.').last.replaceAll(RegExp(r'0+$'), '');
      return frac.length.clamp(0, 10);
    }
    if (price >= 1000) return 2;
    if (price >= 1) return 4;
    if (price >= 0.01) return 5;
    return 8;
  }
}
