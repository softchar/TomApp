import 'package:tomapp/models/rule_r_observation.dart';

/// 规则 R 判定器（纯函数逻辑，无网络、无存储、无 Flutter 依赖）。
///
/// 判定口径（每根 4h K 线收盘后评估，只用已收盘 K 线）：
/// ```
/// move    = 本根收盘 / 上一根收盘 - 1              ≥ 8%
/// vr      = 本根成交量 / 前 20 根成交量均值         ≥ 3
/// prior20 = 上一根收盘 / 20 根之前的收盘 - 1        ∈ [5%, 20%)
/// liq     = 前 30 天日均成交额(USDT)                < 5 亿
/// 剔除 4h 根 open time 落在 16:00 / 20:00 UTC（北京 0–8 点）
/// 同合约 24 小时内只提醒一次
/// ```
/// **不加资金费率过滤**（研究结论：加了更差）。
///
/// 该判定只用于「收敛注意力」的观察提醒，不产生任何方向或仓位结论。
class RuleRDetector {
  final RuleRParams params;

  const RuleRDetector({this.params = const RuleRParams()});

  /// 第一道过滤：用**已收盘那根的收盘价**算事件根的涨幅。
  ///
  /// 这就是规则定义里的 `move = close(B) / close(B−1) − 1`，唯一的区别是不做
  /// 门槛判断（调用方自己比），也不依赖任何实时价 —— 实时价在收盘后可能已经回撤，
  /// 用它当分子会漏事件（真机 2026-12-13 的假阴性就是这样产生的）。
  ///
  /// [bars] 可以包含未收盘的 K 线（会被剔除）。返回 `null` 表示**数据不足、无法判断**：
  /// 调用方必须把 null 当成「不确定 → 送去完整评估」，**不能**当成「不通过」，
  /// 否则新上市/历史太短的合约会被静默漏掉。
  double? closedMove({
    required List<RuleRBar> bars,
    required DateTime barOpenUtc,
    required DateTime nowUtc,
  }) {
    final closed = bars.where((b) => b.isClosedAt(nowUtc)).toList();
    if (closed.length < 2) return null;

    final target = barOpenUtc.toUtc();
    final i = closed.indexWhere((b) => b.openTimeUtc.isAtSameMomentAs(target));
    if (i < 1) return null;

    final prevClose = closed[i - 1].close;
    if (prevClose <= 0) return null;
    return closed[i].close / prevClose - 1;
  }

  /// 评估一个合约。
  ///
  /// [bars] 可以是已经包含「正在走的那根」的原始 klines 序列——
  /// 本函数会先按 [nowUtc] 过滤掉未收盘的 K 线（这是「只用已收盘 K 线」的
  /// 唯一实现点，禁止在调用侧重复裁剪）。
  ///
  /// [lastAlertUtc] 为该合约上次推送时间（UTC），用于 24h 冷却判定。
  RuleRDecision evaluate({
    required String symbol,
    required List<RuleRBar> bars,
    required DateTime nowUtc,
    DateTime? lastAlertUtc,
  }) {
    // ── 1. 只用已收盘 K 线 ───────────────────────────────
    final closed = bars.where((b) => b.isClosedAt(nowUtc)).toList();

    // 需要：事件根 + 前 20 根量（i-20..i-1）+ prior20 起点（i-21）
    final minBars = params.lookbackBars + 2;
    if (closed.length < minBars) {
      return RuleRDecision(
        triggered: false,
        symbol: symbol,
        rejectReason: RuleRRejectReason.notEnoughBars,
      );
    }

    final i = closed.length - 1;
    final eventBar = closed[i];
    final prevBar = closed[i - 1];

    // ── 2. 三个价格/量指标 ───────────────────────────────
    final move = prevBar.close == 0 ? 0.0 : eventBar.close / prevBar.close - 1;

    // 前 20 根（不含事件根）成交量均值
    var volSum = 0.0;
    for (var k = i - params.lookbackBars; k <= i - 1; k++) {
      volSum += closed[k].volume;
    }
    final volMean = volSum / params.lookbackBars;
    final volRatio = volMean == 0 ? 0.0 : eventBar.volume / volMean;

    // prior20 = 上一根收盘 / 20 根之前的收盘 - 1
    final anchor = closed[i - 1 - params.lookbackBars].close;
    final prior20 = anchor == 0 ? 0.0 : prevBar.close / anchor - 1;

    // ── 3. liq：前 30 天日均成交额（USDT）─────────────────
    // 用事件根之前 liqDays 天（liqDays×6 根 4h）的 quoteVolume 求和 ÷ 天数，
    // 与「日线 quoteVolume 均值」等价，但不需要额外一次 /klines 请求。
    final liqWindowStart = i - params.liqWindowBars;
    final liqBars = liqWindowStart >= 0
        ? closed.sublist(liqWindowStart, i)
        : closed.sublist(0, i);
    final liqDaysAvailable = liqBars.length / 6.0;
    double? liqUsdt;
    if (liqDaysAvailable >= 1.0) {
      var quoteSum = 0.0;
      for (final b in liqBars) {
        quoteSum += b.quoteVolume;
      }
      liqUsdt = quoteSum / liqDaysAvailable;
    }

    final base = RuleRDecision(
      triggered: false,
      symbol: symbol,
      barOpenTimeUtc: eventBar.openTimeUtc,
      barCloseTimeUtc: eventBar.closeTimeUtc,
      move: move,
      volRatio: volRatio,
      prior20: prior20,
      liqUsdt: liqUsdt,
      entry: eventBar.close,
    );

    // ── 4. 门槛判定（顺序即日志中的拒绝原因优先级）────────
    // 边界用 1e-9 的相对容差，避免 120/100-1 = 0.19999999999999996 这类
    // 浮点误差把「恰好 20%」「恰好 8%」判反。
    const eps = 1e-9;
    final movePct = move * 100;
    final prior20Pct = prior20 * 100;

    if (movePct < params.minMovePct - eps) {
      return base._reject(RuleRRejectReason.moveTooSmall);
    }
    if (volRatio < params.minVolRatio - eps) {
      return base._reject(RuleRRejectReason.volumeTooLow);
    }
    if (prior20Pct < params.prior20MinPct - eps) {
      return base._reject(RuleRRejectReason.prior20TooLow);
    }
    if (prior20Pct >= params.prior20MaxPct - eps) {
      return base._reject(RuleRRejectReason.prior20TooHigh);
    }
    if (liqUsdt == null) {
      return base._reject(RuleRRejectReason.liqUnknown);
    }
    if (liqUsdt >= params.maxLiqUsdt * (1 - eps)) {
      return base._reject(RuleRRejectReason.tooLiquid);
    }
    if (params.excludedBarOpenHoursUtc
        .contains(eventBar.openTimeUtc.toUtc().hour)) {
      return base._reject(RuleRRejectReason.excludedWindow);
    }
    if (lastAlertUtc != null) {
      final since = nowUtc.difference(lastAlertUtc.toUtc());
      if (since >= Duration.zero && since < params.cooldown) {
        return base._reject(RuleRRejectReason.cooldown);
      }
    }

    return RuleRDecision(
      triggered: true,
      symbol: symbol,
      barOpenTimeUtc: eventBar.openTimeUtc,
      barCloseTimeUtc: eventBar.closeTimeUtc,
      move: move,
      volRatio: volRatio,
      prior20: prior20,
      liqUsdt: liqUsdt,
      entry: eventBar.close,
    );
  }
}

extension on RuleRDecision {
  RuleRDecision _reject(String reason) {
    return RuleRDecision(
      triggered: false,
      symbol: symbol,
      rejectReason: reason,
      barOpenTimeUtc: barOpenTimeUtc,
      barCloseTimeUtc: barCloseTimeUtc,
      move: move,
      volRatio: volRatio,
      prior20: prior20,
      liqUsdt: liqUsdt,
      entry: entry,
    );
  }
}
