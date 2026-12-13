import 'package:tomapp/models/funding_rate.dart';
import 'package:tomapp/models/kline_data.dart';
import 'package:tomapp/models/rebound_signal.dart';
import 'package:tomapp/services/binance_api_service.dart';
import 'package:tomapp/services/technical_indicators.dart';

import 'ai_signal_context.dart';

/// 把业务信号变成 AI 输入上下文。抽象出来是为了在单测里注入假数据源
/// （`flutter-feature-delivery` 的口径：数据源可注入，调用次数才可断言）。
abstract class AiContextLoader {
  Future<AiSignalContext> load(ReboundSignal signal);
}

/// 反弹信号的上下文装载器。
///
/// 网络开销：2 次请求（最近 60 根 K 线 + 单个合约资金费率），都是 weight=1。
/// 只在用户主动点「AI 解读」时发生，不参与后台扫描。
class ReboundAiContextLoader implements AiContextLoader {
  /// 取 60 根便于计算 RSI/ATR 与量比，最终只喂最近 [AiSignalContext.maxBars] 根。
  static const int fetchLimit = 60;

  final Future<List<dynamic>> Function(
      {required String symbol, required String interval, required int limit})
      fetchKlines;
  final Future<FundingRate?> Function(String symbol) fetchFunding;
  final DateTime Function() clock;

  ReboundAiContextLoader({
    Future<List<dynamic>> Function(
            {required String symbol,
            required String interval,
            required int limit})?
        klineFetcher,
    Future<FundingRate?> Function(String symbol)? fundingFetcher,
    DateTime Function()? clock,
  })  : fetchKlines = klineFetcher ??
            (({required String symbol,
                    required String interval,
                    required int limit}) =>
                BinanceApiService().getRecentKlines(
                    symbol: symbol, interval: interval, limit: limit)),
        fetchFunding = fundingFetcher ??
            ((symbol) => BinanceApiService().getFundingRateBySymbol(symbol)),
        clock = clock ?? DateTime.now;

  @override
  Future<AiSignalContext> load(ReboundSignal signal) async {
    final nowUtc = clock().toUtc();
    final tfMs = timeframeMs(signal.timeframe);

    // 信号自身的数值不依赖网络，先备好——行情取不到时仍能出本地摘要。
    final metrics = <String, num>{
      'dropMagnitude': signal.dropMagnitude,
      'recoveryRatio': signal.recoveryRatio,
      'speed': signal.speed,
      'score': signal.score,
      'deadCatRiskScore': signal.deadCatRiskScore,
      'entryPrice': signal.entryPrice,
      'swingLowPrice': signal.swingLowPrice,
      'swingHighPrice': signal.swingHighPrice,
    };

    var window = const <KlineData>[];
    try {
      final raw = await fetchKlines(
        symbol: signal.symbol,
        interval: signal.timeframe,
        limit: fetchLimit,
      );
      final all = raw
          .whereType<List<dynamic>>()
          .map(KlineData.fromBinanceResponse)
          .toList(growable: false);

      // 只用已收盘 K 线：这是唯一实现点，调用侧不再二次裁剪。
      final closed = all
          .where((k) =>
              k.time.millisecondsSinceEpoch + tfMs <=
              nowUtc.millisecondsSinceEpoch)
          .toList(growable: false);
      if (closed.length >= AiSignalContext.maxBars) {
        window = closed.sublist(closed.length - AiSignalContext.maxBars);

        // 指标只在窗口足够时才算——不足时宁可不给，也不给错的值。
        final indicators = TechnicalIndicators();
        final atr = indicators.atr(closed, period: 14);
        if (atr != null) metrics['atr'] = atr;
        final rsi = indicators.rsi(closed, period: 14);
        if (rsi != null) metrics['rsi'] = rsi;
        final volumeRatio = _volumeRatio(closed);
        if (volumeRatio != null) metrics['volumeRatio'] = volumeRatio;
      }
    } catch (_) {
      // 行情不可用 / K 线不足：只带信号自身数值的降级上下文。
      // 服务层看到 bars 为空会跳过云端调用（不花钱、不产出低质答案）。
      window = const <KlineData>[];
    }

    FundingRate? funding;
    try {
      funding = await fetchFunding(signal.symbol);
    } catch (_) {
      // 资金费率拿不到不影响解读，只是少一个证据字段。
      funding = null;
    }
    if (funding != null && funding.fundingRate != 0) {
      metrics['fundingRate'] = funding.fundingRate;
      final nextMs = funding.estimatedSettleTime.toInt();
      if (nextMs > 0) {
        final hours = (nextMs - nowUtc.millisecondsSinceEpoch) / 3600000.0;
        if (hours >= 0) {
          metrics['fundingHoursToNext'] = double.parse(hours.toStringAsFixed(1));
        }
      }
    }

    return AiSignalContext(
      symbol: signal.symbol,
      timeframe: signal.timeframe,
      kind: 'rebound',
      barTimeUtc: signal.timestamp.toUtc(),
      metrics: metrics,
      meta: {
        if (signal.confluenceFilters.isNotEmpty)
          'confluence': signal.confluenceFilters.map(_filterLabel).join('、'),
      },
      bars: window
          .map((k) => AiBarSummary(
                openTimeMs: k.time.millisecondsSinceEpoch,
                open: k.open,
                high: k.high,
                low: k.low,
                close: k.close,
                volume: k.volume,
              ))
          .toList(growable: false),
    );
  }

  /// 最后一根已收盘 K 线成交量 / 前 20 根均量。不足 21 根返回 null。
  static double? _volumeRatio(List<KlineData> closed) {
    if (closed.length < 22) return null;
    final last = closed.last;
    var sum = 0.0;
    for (var i = closed.length - 21; i < closed.length - 1; i++) {
      sum += closed[i].volume;
    }
    final mean = sum / 20;
    if (mean == 0) return null;
    return last.volume / mean;
  }

  static String _filterLabel(ConfluenceType type) {
    switch (type) {
      case ConfluenceType.rsiOversoldTurning:
        return 'RSI 超卖拐头';
      case ConfluenceType.volumeConfirmation:
        return '回补段放量确认';
      case ConfluenceType.atSupportLevel:
        return '位于支撑位附近';
      case ConfluenceType.bullishCandlePattern:
        return '看涨 K 线形态';
    }
  }

  /// 周期字符串 → 毫秒。
  static int timeframeMs(String timeframe) {
    switch (timeframe) {
      case '1m':
        return 60000;
      case '5m':
        return 300000;
      case '15m':
        return 900000;
      case '30m':
        return 1800000;
      case '1h':
        return 3600000;
      case '4h':
        return 14400000;
      case '1d':
        return 86400000;
      default:
        return 3600000;
    }
  }
}
