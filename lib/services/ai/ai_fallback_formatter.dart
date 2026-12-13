import 'ai_signal_context.dart';

/// 本地规则摘要（纯函数，零 I/O）。
///
/// 三重用途：
/// 1. AI 未配置 / 无网 / 超预算 / 校验失败时的**降级展示**；
/// 2. 云端解读的**对照基线**——用户能看出云端多说了什么；
/// 3. 单测里锁死格式，保证降级路径不会退化成空白。
///
/// 只输出输入里已有的数字，不做任何推断。
class AiFallbackFormatter {
  static String format(AiSignalContext ctx) {
    switch (ctx.kind) {
      case 'rebound':
        return _rebound(ctx);
      case 'ruleR':
        return _ruleR(ctx);
      default:
        return _generic(ctx);
    }
  }

  static String _rebound(AiSignalContext ctx) {
    final m = ctx.metrics;
    final parts = <String>[];

    final drop = _num(m, 'dropMagnitude');
    final recovery = _num(m, 'recoveryRatio');
    final speed = _num(m, 'speed');
    final score = _num(m, 'score');
    final deadCat = _num(m, 'deadCatRiskScore');

    final head = StringBuffer('${ctx.symbol} ${ctx.timeframe}：');
    if (drop != null) head.write('下跌 ${drop.toStringAsFixed(1)}×ATR');
    if (recovery != null) {
      final pct = (recovery * 100).toStringAsFixed(0);
      head.write(drop != null ? ' 后回补 $pct%' : '回补 $pct%');
    }
    if (speed != null) head.write('，用 ${speed.toStringAsFixed(0)} 根 K 线');
    if (score != null) head.write('，综合评分 ${score.toStringAsFixed(0)}/100');
    if (deadCat != null) {
      head.write('，死猫风险 ${deadCat.toStringAsFixed(0)}/100');
    }
    parts.add('${head.toString()}。');

    final entry = _num(m, 'entryPrice');
    final low = _num(m, 'swingLowPrice');
    final high = _num(m, 'swingHighPrice');
    if (entry != null || low != null || high != null) {
      final line = StringBuffer('参考价位：');
      if (entry != null) line.write('确认收盘 ${_price(entry)}');
      if (low != null) line.write('，下跌段低点 ${_price(low)}（跌破则反弹逻辑失效）');
      if (high != null) line.write('，下跌段起点 ${_price(high)}');
      parts.add('${line.toString()}。');
    }

    final funding = _num(m, 'fundingRate');
    final ratio = _num(m, 'topLongShortAccountRatio');
    if (funding != null || ratio != null) {
      final line = StringBuffer('市场结构：');
      if (funding != null) {
        line.write('资金费率 ${(funding * 100).toStringAsFixed(4)}%');
      }
      if (ratio != null) {
        line.write('${funding != null ? "，" : ""}大户多空比 ${ratio.toStringAsFixed(2)}');
      }
      parts.add('${line.toString()}。');
    }

    final filters = ctx.meta['confluence'];
    if (filters != null && filters.isNotEmpty) {
      parts.add('通过的共振过滤器：$filters。');
    }

    parts.add('（本条为本地规则摘要，未调用云端模型）');
    return parts.join('\n');
  }

  static String _ruleR(AiSignalContext ctx) {
    final m = ctx.metrics;
    final parts = <String>[];
    final move = _num(m, 'move');
    final volRatio = _num(m, 'volumeRatio');
    final prior20 = _num(m, 'prior20');
    final head = StringBuffer('${ctx.symbol} ${ctx.timeframe}：');
    if (move != null) head.write('本根涨跌 ${(move * 100).toStringAsFixed(1)}%');
    if (volRatio != null) head.write('，量比 ${volRatio.toStringAsFixed(1)}');
    if (prior20 != null) {
      head.write('，前 20 根累计 ${(prior20 * 100).toStringAsFixed(1)}%');
    }
    parts.add('${head.toString()}。');

    final entry = _num(m, 'entry');
    final stop = _num(m, 'stopPrice');
    final target = _num(m, 'targetPrice');
    if (entry != null) {
      final line = StringBuffer('参考价位：事件根收盘 ${_price(entry)}');
      if (stop != null) line.write('，灾难止损位 ${_price(stop)}');
      if (target != null) line.write('，48h 目标位 ${_price(target)}');
      parts.add('${line.toString()}。');
    }

    final lastClose = _num(m, 'lastClose');
    final sinceEntry = _num(m, 'pctSinceEntry');
    final barsSince = _num(m, 'barsSinceEvent');
    if (lastClose != null) {
      final line = StringBuffer('事件之后：');
      line.write('最近收盘 ${_price(lastClose)}');
      if (sinceEntry != null) {
        line.write('（相对入场 ${(sinceEntry * 100).toStringAsFixed(1)}%）');
      }
      if (barsSince != null) {
        line.write('，已过 ${barsSince.toStringAsFixed(0)} 根 4h');
      }
      parts.add('${line.toString()}。');
    }

    parts.add('（本条为本地规则摘要，未调用云端模型）');
    return parts.join('\n');
  }

  static String _generic(AiSignalContext ctx) {
    final entries = ctx.metrics.entries
        .map((e) => '${e.key}=${e.value}')
        .join('，');
    return '${ctx.symbol} ${ctx.timeframe}：$entries。\n（本条为本地规则摘要，未调用云端模型）';
  }

  static double? _num(Map<String, num> m, String key) {
    final v = m[key];
    return v?.toDouble();
  }

  /// 价格展示：大于 1 保留 2-4 位，小于 1 保留 6 位有效位。
  static String _price(double v) {
    if (v >= 1000) return v.toStringAsFixed(2);
    if (v >= 1) return v.toStringAsFixed(3);
    return v.toStringAsFixed(6);
  }
}
