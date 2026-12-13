/// 价格格式化（全项目唯一实现）。
///
/// 为什么必须统一：价格的小数位不是审美问题。固定 2 位的写法会把
/// `0.00001234` 显示成 `0.00`，而 6 万级别的价格用 8 位又会变成噪声。
/// 正确做法是**优先用交易所给的 tickSize**（最小变动单位），
/// tickSize 未知时按价格量级兜底。
///
/// 与 `RuleRMessage.formatPrice` 是同一套规则，后者已改为委托到这里。
class PriceFormatter {
  const PriceFormatter._();

  /// 按 tickSize / 价格量级格式化。
  ///
  /// 例：tickSize `0.0001` → 4 位（4.3115）；`0.01` → 2 位；`1` → 0 位。
  static String format(double price, {double tickSize = 0}) {
    return price.toStringAsFixed(decimalsFor(tickSize, price));
  }

  /// 由 tickSize / 价格量级推导小数位数（0–10）。
  static int decimalsFor(double tickSize, double price) {
    if (tickSize > 0 && tickSize.isFinite) {
      // 用固定小数位再裁尾零，避免 1e-8 这类科学计数法
      // （`1e-8.toString()` == "1e-8"，直接数小数位会得到 0）。
      final text = tickSize.toStringAsFixed(10);
      final frac = text.split('.').last.replaceAll(RegExp(r'0+$'), '');
      return frac.length.clamp(0, 10);
    }
    if (price >= 1000) return 2;
    if (price >= 10) return 3;
    if (price >= 1) return 4;
    if (price >= 0.01) return 6;
    return 8;
  }
}
