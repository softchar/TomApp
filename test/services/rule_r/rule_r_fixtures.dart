import 'package:tomapp/models/rule_r_observation.dart';

/// 规则 R 单测用的 K 线夹具。
///
/// 默认构造一段 **22 根已收盘 4h K 线**，数值刚好满足规则 R 的全部条件：
/// - prior20（bars[20].close / bars[0].close − 1）= 108 / 100 − 1 = **+8%** ∈ [5%,20%)
/// - move（bars[21] / bars[20] − 1）= 121.9 / 108 − 1 = **+12.87%** ≥ 8%
/// - vr（bars[21].volume / bars[1..20] 均量）= 600 / 100 = **6** ≥ 3
/// - liq（事件根之前 21 根 quoteVolume ÷ 3.5 天）= **liqTarget**（USDT）
///
/// 下标约定：[closedCount]==22 时 anchor=0、prev=20、event=21；
/// 一般地 anchor = closedCount − 22、prev = closedCount − 2、event = closedCount − 1。
List<RuleRBar> barSeries({
  required DateTime tailBarOpenUtc,
  int closedCount = 22,
  double anchorClose = 100.0,
  double flatClose = 100.0,
  double prevClose = 108.0,
  double eventClose = 121.9,
  double baseVolume = 100,
  double eventVolume = 600,
  double liqTarget = 62000000,
}) {
  final quotePerBar = liqTarget / 6; // liq = 6 × quotePerBar（与窗口长度无关）
  final anchorIndex = closedCount - 22;
  final prevIndex = closedCount - 2;
  final eventIndex = closedCount - 1;

  return List.generate(closedCount, (k) {
    final openUtc = tailBarOpenUtc.subtract(
      Duration(hours: 4 * (closedCount - 1 - k)),
    );
    double close;
    if (k == eventIndex) {
      close = eventClose;
    } else if (k == prevIndex) {
      close = prevClose;
    } else if (k == anchorIndex) {
      close = anchorClose;
    } else {
      close = flatClose;
    }
    return RuleRBar(
      openTimeUtc: openUtc,
      close: close,
      volume: k == eventIndex ? eventVolume : baseVolume,
      quoteVolume: quotePerBar,
    );
  });
}

/// 追加一根「还在走」的未收盘 4h K 线（收盘时间晚于 now）。
RuleRBar formingBar({
  required DateTime tailBarOpenUtc,
  double close = 200,
  double volume = 100000,
  int offsetBars = 1,
}) {
  return RuleRBar(
    openTimeUtc: tailBarOpenUtc.add(Duration(hours: 4 * offsetBars)),
    close: close,
    volume: volume,
    quoteVolume: 10000000,
  );
}
