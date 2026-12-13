import 'dart:math';

/// 一根已收盘 K 线的紧凑摘要（喂给 LLM 的最小必要信息）。
class AiBarSummary {
  /// 开盘时间（UTC 毫秒）。
  final int openTimeMs;
  final double open;
  final double high;
  final double low;
  final double close;
  final double volume;

  const AiBarSummary({
    required this.openTimeMs,
    required this.open,
    required this.high,
    required this.low,
    required this.close,
    required this.volume,
  });

  /// 紧凑数组：[开盘时间ms, 开, 高, 低, 收, 量]。
  /// 数值统一截到 6 位有效数字，避免长小数把 token 数推高。
  List<num> toCompactList() {
    return <num>[
      openTimeMs,
      _sig(open),
      _sig(high),
      _sig(low),
      _sig(close),
      _sig(volume),
    ];
  }

  static num _sig(double v) {
    if (v == 0 || !v.isFinite) return 0;
    final magnitude = (log(v.abs()) / ln10).floor();
    final decimals = (6 - magnitude - 1).clamp(0, 12);
    return double.parse(v.toStringAsFixed(decimals));
  }
}

/// 一次 AI 解读的输入上下文（纯数据，无 I/O）。
///
/// 设计约束（per 方案 §4.2）：
/// - [metrics] 只放**已经算好的数值**，LLM 不做任何计算；
/// - [meta] 放非数值标签（周期、共振过滤器名等）；
/// - [bars] 放已收盘 K 线，最多 [maxBars] 根；
/// - 数值集合 [numericUniverse] 是「幻觉闸门」的白名单来源。
class AiSignalContext {
  /// 最多喂给模型的 K 线根数。40 根足够表达形态，又把 token 控制在 ~1.3k。
  static const int maxBars = 40;

  final String symbol;
  final String timeframe;

  /// 信号类型标识：`rebound` / `ruleR`。
  final String kind;

  /// 信号所在 K 线的**收盘时间**（UTC），作为缓存键的一部分。
  final DateTime barTimeUtc;

  /// 信号自身的结构化数值（评分、跌幅、回补比例、参考价位等）。
  final Map<String, num> metrics;

  /// 非数值补充信息（共振过滤器、判定口径等）。
  final Map<String, String> meta;

  /// 已收盘 K 线，时间升序。
  final List<AiBarSummary> bars;

  const AiSignalContext({
    required this.symbol,
    required this.timeframe,
    required this.kind,
    required this.barTimeUtc,
    required this.metrics,
    this.meta = const {},
    this.bars = const [],
  });

  /// 缓存键：同一根 K 线只算一次。
  /// prompt 版本在缓存存储层再拼（换 prompt 自动失效）。
  String get cacheKey =>
      '$kind|$symbol|$timeframe|${barTimeUtc.millisecondsSinceEpoch}';

  /// 供 prompt 使用的主体 JSON（不含 K 线）。
  Map<String, dynamic> toPromptJson() {
    return {
      'symbol': symbol,
      'timeframe': timeframe,
      'signalKind': kind,
      'barCloseTimeUtc':
          '${barTimeUtc.toUtc().toIso8601String().substring(0, 19)}Z',
      'metrics': metrics,
      if (meta.isNotEmpty) 'meta': meta,
    };
  }

  /// 白名单数值集合原始值（不含派生/换算变体，那部分由 grounding 模块扩展）。
  Set<double> rawNumbers() {
    final out = <double>{};
    for (final v in metrics.values) {
      out.add(v.toDouble());
    }
    for (final bar in bars) {
      out.addAll([
        bar.open,
        bar.high,
        bar.low,
        bar.close,
        bar.volume,
      ]);
    }
    return out;
  }
}
