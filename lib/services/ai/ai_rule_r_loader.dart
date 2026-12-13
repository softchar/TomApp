import 'package:tomapp/models/kline_data.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/binance_api_service.dart';

import 'ai_signal_context.dart';

/// 规则 R 观察提醒的上下文装载器。
///
/// 与反弹的装载器口径一致：只用已收盘 K 线、只喂最近 40 根、数据源可注入。
/// 额外把「事件之后发生了什么」预先算成指标（barsSinceEvent / lastClose /
/// pctSinceEntry），让模型**不需要做任何计算**——这是数值对齐闸门能守住的前提。
class RuleRAiContextLoader {
  /// 取 80 根 4h（≈13 天）便于回看事件根与后续走势，最终只喂 40 根。
  static const int fetchLimit = 80;

  /// 4h 周期毫秒数。
  static const int barMs = 14400000;

  final Future<List<dynamic>> Function(
      {required String symbol, required String interval, required int limit})
      fetchKlines;
  final DateTime Function() clock;

  RuleRAiContextLoader({
    Future<List<dynamic>> Function(
            {required String symbol,
            required String interval,
            required int limit})?
        klineFetcher,
    DateTime Function()? clock,
  })  : fetchKlines = klineFetcher ??
            (({required String symbol,
                    required String interval,
                    required int limit}) =>
                BinanceApiService().getRecentKlines(
                    symbol: symbol, interval: interval, limit: limit)),
        clock = clock ?? DateTime.now;

  Future<AiSignalContext> load(RuleRObservation obs) async {
    final nowUtc = clock().toUtc();

    // 事件之后已收的 4h 根数：纯时间算术，不依赖网络，保证离线也能出摘要。
    final elapsedMs =
        nowUtc.millisecondsSinceEpoch - obs.barCloseTimeUtc.millisecondsSinceEpoch;
    final barsSinceEvent =
        elapsedMs <= 0 ? 0 : (elapsedMs / barMs).floor();

    List<KlineData> window = const [];
    double? lastClose;
    try {
      final raw = await fetchKlines(
        symbol: obs.symbol,
        interval: '4h',
        limit: fetchLimit,
      );
      final all = raw
          .whereType<List<dynamic>>()
          .map(KlineData.fromBinanceResponse)
          .toList(growable: false);
      // 只用已收盘 K 线：唯一实现点。
      final closed = all
          .where((k) =>
              k.time.millisecondsSinceEpoch + barMs <=
              nowUtc.millisecondsSinceEpoch)
          .toList(growable: false);
      if (closed.length >= AiSignalContext.maxBars) {
        window = closed.sublist(closed.length - AiSignalContext.maxBars);
        lastClose = window.last.close;
      }
    } catch (_) {
      // 行情不可用：只带宽度的降级上下文，本地摘要仍然可读；
      // 服务层看到 bars 为空会跳过云端调用（不花钱、不产出低质答案）。
      window = const [];
    }

    final metrics = <String, num>{
      'move': obs.movePct / 100,
      'volumeRatio': obs.volRatio,
      'prior20': obs.prior20Pct / 100,
      'liqUsdt': obs.liqUsdt,
      'entry': obs.entry,
      'stopPrice': obs.stop,
      'targetPrice': obs.target,
      'barsSinceEvent': barsSinceEvent,
    };
    if (lastClose != null) {
      metrics['lastClose'] = lastClose;
      if (obs.entry != 0) metrics['pctSinceEntry'] = lastClose / obs.entry - 1;
    }

    return AiSignalContext(
      symbol: obs.symbol,
      timeframe: '4h',
      kind: 'ruleR',
      barTimeUtc: obs.barCloseTimeUtc,
      metrics: metrics,
      meta: const {
        'ruleRNote':
            '规则 R 是观察提醒口径（4h 单根涨幅≥8% + 量比≥3 + 前 20 根累计 5–20% + '
                '前 30 天日均成交额<5 亿 USDT，且剔除 16:00/20:00 UTC 开盘的根）。'
                '它不产生任何方向或仓位结论。',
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
}
