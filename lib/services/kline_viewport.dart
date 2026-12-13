/// K 线视窗计算（纯函数，零 I/O，无 Flutter 依赖）。
///
/// 从 `FlChartKlineWidget` 里抽出来的三个决策点，因为它们是「切换周期后
/// 窗口不再自适应」的三处根因，且都适合离机单测：
///
/// 1. [priceRange]：可见价格区间。旧实现用 `±8%×价格` 当地板，导致
///    1m/5m 上真实波动很小时蜡烛被压成一条横线（窗口不跟 K 线高低走）；
///    同时旧实现没有任何余量，影线正好顶到框边。
/// 2. [reanchorRightEdge]：切换周期后右端索引怎么落。索引只对当前周期的
///    数组有意义，跨周期沿用旧索引会让窗口停在一段过时的数据上。
/// 3. [visibleRange]：把右端索引 + 容量换成闭区间，并夹回合法范围。
library;

class KlineViewport {
  /// 上下各留的余量比例（占可见价差的比例）。0.08 → 总高度 = 价差 × 1.16。
  static const double defaultPadRatio = 0.08;

  /// 可见价格完全走平（或只有一个价格）时的兜底半宽（占价格的比例）。
  static const double flatFallbackRatio = 0.005;

  /// 可见价格区间。
  ///
  /// 与旧实现的关键差别：**没有"最小 ±8%×价格"的地板**。
  /// 地板会让 0.2% 的波动显示成 16%，等价于"窗口不跟随 K 线高低"。
  /// 只在完全走平时用 [flatFallbackRatio] 兜底，避免零高度把绘制除零。
  static ({double min, double max}) priceRange({
    required double dataMin,
    required double dataMax,
    double padRatio = defaultPadRatio,
    double fallbackRatio = flatFallbackRatio,
  }) {
    if (!dataMin.isFinite || !dataMax.isFinite) {
      // 调用方给了空窗口（理论上不会发生，这里是防御而不是正常路径）
      return (min: 0, max: 1);
    }
    var lo = dataMin;
    var hi = dataMax;
    if (hi < lo) {
      final t = lo;
      lo = hi;
      hi = t;
    }
    final span = hi - lo;
    final scale = hi.abs() > lo.abs() ? hi.abs() : lo.abs();
    if (span <= 0 || (scale > 0 && span / scale < 1e-9)) {
      final half = (scale > 0 ? scale : 1) * fallbackRatio;
      return (min: hi - half, max: hi + half);
    }
    final pad = span * padRatio;
    return (min: lo - pad, max: hi + pad);
  }

  /// 数据/周期切换后重新锚定右端索引。
  ///
  /// - [followLatest] 为真（用户没往左拖过）→ 钉到最后一根；
  /// - 否则按 [anchorTimeMs]（切换前那一屏最右一根的时间）重新定位，
  ///   因为索引是周期相关的：拿 15m 的索引去乘 1m 的数组会停在过时区间。
  static int reanchorRightEdge({
    required List<int> barTimesMs,
    required int? anchorTimeMs,
    required bool followLatest,
  }) {
    if (barTimesMs.isEmpty) return 0;
    final last = barTimesMs.length - 1;
    if (followLatest || anchorTimeMs == null) return last;
    if (anchorTimeMs < barTimesMs.first) return 0;
    if (anchorTimeMs >= barTimesMs[last]) return last;
    // 二分：最后一个 time ≤ anchor
    var lo = 0;
    var hi = last;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (barTimesMs[mid] <= anchorTimeMs) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  /// 可见窗口（闭区间，含 capacity 根）。
  static ({int start, int end}) visibleRange({
    required int barCount,
    required double rightEdge,
    required int capacity,
  }) {
    if (barCount <= 0) return (start: 0, end: 0);
    final end = rightEdge.isNaN
        ? barCount - 1
        : rightEdge.round().clamp(0, barCount - 1).toInt();
    final cap = capacity < 1 ? 1 : capacity;
    final start = (end - cap + 1).clamp(0, end);
    return (start: start, end: end);
  }
}
