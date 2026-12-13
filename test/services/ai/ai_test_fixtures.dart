import 'package:tomapp/models/rebound_signal.dart';
import 'package:tomapp/services/ai/ai_signal_context.dart';

/// AI 模块测试用的固定上下文（不依赖网络、不依赖时间）。
AiSignalContext buildTestContext({
  String symbol = 'ETHUSDT',
  String timeframe = '15m',
  int barCount = AiSignalContext.maxBars,
  DateTime? barTime,
}) {
  final base = barTime ?? DateTime.utc(2026, 12, 13, 8, 15);
  final bars = List<AiBarSummary>.generate(barCount, (i) {
    final t = base.subtract(Duration(minutes: 15 * (barCount - i)));
    final close = 3050.0 + i * 2.5;
    return AiBarSummary(
      openTimeMs: t.millisecondsSinceEpoch,
      open: close - 1.5,
      high: close + 3.0,
      low: close - 4.0,
      close: close,
      volume: 12000 + i * 40.0,
    );
  });

  return AiSignalContext(
    symbol: symbol,
    timeframe: timeframe,
    kind: 'rebound',
    barTimeUtc: base,
    metrics: {
      'dropMagnitude': 2.53,
      'recoveryRatio': 0.62,
      'speed': 2,
      'score': 68,
      'deadCatRiskScore': 45,
      'entryPrice': 3128.44,
      'swingLowPrice': 3044.10,
      'swingHighPrice': 3246.80,
      'fundingRate': 0.00031,
      'topLongShortAccountRatio': 2.14,
      'rsi': 31.8,
      'atr': 44.2,
      'volumeRatio': 2.4,
    },
    meta: const {'confluence': 'RSI 超卖拐头、回补段放量确认'},
    bars: bars,
  );
}

/// 固定信号（供 Provider / Loader 测试使用）。
ReboundSignal buildTestSignal({
  String symbol = 'ETHUSDT',
  String timeframe = '15m',
  DateTime? timestamp,
}) {
  final ts = timestamp ?? DateTime.utc(2026, 12, 13, 8, 15);
  return ReboundSignal(
    symbol: symbol,
    timeframe: timeframe,
    dropMagnitude: 2.53,
    recoveryRatio: 0.62,
    speed: 2,
    confluenceFilters: const {
      ConfluenceType.rsiOversoldTurning,
      ConfluenceType.volumeConfirmation,
    },
    score: 68,
    deadCatRiskScore: 45,
    entryPrice: 3128.44,
    swingLowPrice: 3044.10,
    swingHighPrice: 3246.80,
    dropStartIndex: 5,
    dropEndIndex: 12,
    recoveryEndIndex: 18,
    timestamp: ts,
  );
}

/// 合法的模型输出（数字全部来自 [buildTestContext]）。
const String validModelOutput = '''
```json
{
  "summary": "ETHUSDT 15m 下跌 2.53 倍 ATR 后回补 62%，用 2 根 K 线完成，综合评分 68。",
  "evidence_for": ["score 68 属中等偏强", "volumeRatio 2.4 显示放量确认"],
  "evidence_against": ["deadCatRiskScore 45 偏中高，假反弹风险不可忽视", "recoveryRatio 0.62 仍未收复半数以上跌幅"],
  "invalidation": "跌破 swingLowPrice 3044.10 则反弹逻辑失效",
  "unknown_notes": ["输入中没有订单簿深度信息"]
}
```''';

/// 编造了输入中不存在数字的输出。
const String hallucinatingModelOutput = '''
{
  "summary": "ETHUSDT 15m 反弹，目标看 3389.77。",
  "evidence_for": ["score 68 尚可"],
  "evidence_against": ["deadCatRiskScore 45 偏高"],
  "invalidation": "跌破 3044.10 失效",
  "unknown_notes": []
}''';
