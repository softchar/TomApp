/// 规则 R（观察提醒）相关数据模型。
///
/// 规则 R 的判定口径来自 `research/pump-rule-final.md` 的终局结论：
/// **只做观察提醒，不做买入信号**。本文件只放纯数据载体，
/// 不含任何交易/下单字段。
///
/// 时间口径约定：所有 API 侧时间一律**UTC**（币安 fapi 的毫秒时间戳），
/// 仅在展示层换算成 UTC+8。
library;

/// 一根 4h K 线（只保留规则 R 用得到的字段）。
class RuleRBar {
  /// 该 K 线开盘时间（UTC）。
  final DateTime openTimeUtc;

  /// 收盘价。
  final double close;

  /// 成交量（基础资产）。
  final double volume;

  /// 成交额（计价资产，USDT）。用于 30 天日均成交额（liq）的计算。
  final double quoteVolume;

  const RuleRBar({
    required this.openTimeUtc,
    required this.close,
    required this.volume,
    this.quoteVolume = 0,
  });

  /// 4h K 线的收盘时间（UTC）。
  DateTime get closeTimeUtc => openTimeUtc.add(RuleRTime.barDuration);

  /// 该 K 线是否已在 [nowUtc] 之前收盘（只用已收盘 K 线）。
  bool isClosedAt(DateTime nowUtc) => !closeTimeUtc.isAfter(nowUtc);

  /// 从币安 fapi `/fapi/v1/klines` 的数组解码。
  ///
  /// 布局：[0]=openTime, [1]=open, [2]=high, [3]=low, [4]=close,
  /// [5]=volume, [6]=closeTime, [7]=quoteAssetVolume。
  factory RuleRBar.fromFapiKline(List<dynamic> raw) {
    if (raw.length < 6) {
      throw ArgumentError('klines 元素过少：${raw.length}');
    }
    return RuleRBar(
      openTimeUtc: DateTime.fromMillisecondsSinceEpoch(
        (raw[0] as num).toInt(),
        isUtc: true,
      ),
      close: double.parse(raw[4].toString()),
      volume: double.parse(raw[5].toString()),
      quoteVolume: raw.length > 7
          ? double.parse(raw[7].toString())
          : 0,
    );
  }
}

/// 规则 R 的时间常量与小工具（4h 边界运算）。
class RuleRTime {
  const RuleRTime._();

  /// 评估周期：4 小时。
  static const Duration barDuration = Duration(hours: 4);

  /// 规则 R 剔除的 4h 根：open time 落在这些 UTC 小时内（16:00 / 20:00 UTC）。
  static const List<int> excludedBarOpenHoursUtc = [16, 20];

  /// 把任意时刻向下取整到 4h 边界（UTC 00/04/08/12/16/20）。
  static DateTime floorToBoundary(DateTime t) {
    final utc = t.toUtc();
    final hour = utc.hour - (utc.hour % 4);
    return DateTime.utc(utc.year, utc.month, utc.day, hour);
  }

  /// 在 [nowUtc] 时刻「最近一根已收盘的 4h 根」的开盘时间。
  ///
  /// 例：now = 16:01 UTC → 正在走的是 16:00 那根，最近收盘的是 12:00 那根。
  static DateTime lastClosedBarOpen(DateTime nowUtc) {
    return floorToBoundary(nowUtc).subtract(barDuration);
  }
}

/// 规则 R 判定参数（默认值即研究文档锁定的口径，不要随意改）。
class RuleRParams {
  /// 本根涨幅门槛（move ≥ 8%）。
  final double minMovePct;

  /// 量比门槛（vr ≥ 3）。
  final double minVolRatio;

  /// 前 20 根累计涨幅下界（含，5%）。
  final double prior20MinPct;

  /// 前 20 根累计涨幅上界（不含，20%）。涨超 20% 是全表最差的一格。
  final double prior20MaxPct;

  /// 流动性上界（liq < 5 亿 USDT，大票剔除）。
  final double maxLiqUsdt;

  /// 同合约提醒冷却时间（24 小时只提醒一次）。
  final Duration cooldown;

  /// 量比 / 前 20 根涨幅所用的回看根数。
  final int lookbackBars;

  /// liq 统计的回看天数（前 30 天日均成交额）。
  final int liqDays;

  /// 剔除推送的 4h 根（open time 的 UTC 小时）。
  final List<int> excludedBarOpenHoursUtc;

  const RuleRParams({
    this.minMovePct = 8.0,
    this.minVolRatio = 3.0,
    this.prior20MinPct = 5.0,
    this.prior20MaxPct = 20.0,
    this.maxLiqUsdt = 500000000, // 5 亿
    this.cooldown = const Duration(hours: 24),
    this.lookbackBars = 20,
    this.liqDays = 30,
    this.excludedBarOpenHoursUtc = RuleRTime.excludedBarOpenHoursUtc,
  });

  /// 计算 liq 需要的前置 4h 根数（30 天 × 6 根/天）。
  int get liqWindowBars => liqDays * 6;
}

/// 判定结果的拒绝原因（可读字符串，直接进日志）。
class RuleRRejectReason {
  static const String notEnoughBars = 'K线根数不足';
  static const String moveTooSmall = 'move 不足';
  static const String volumeTooLow = 'vr 不足';
  static const String prior20TooLow = 'prior20 < 5%';
  static const String prior20TooHigh = 'prior20 ≥ 20%';
  static const String tooLiquid = '大票剔除（liq ≥ 5 亿）';
  static const String liqUnknown = 'liq 数据不足';
  static const String excludedWindow = '16–24 UTC 窗口剔除';
  static const String cooldown = '24h 冷却中';
}

/// 单合约单根 K 线的判定结果。
class RuleRDecision {
  /// 是否触发（全部条件通过）。
  final bool triggered;

  /// 被拒原因（[triggered] 为 true 时是 null）。
  final String? rejectReason;

  final String symbol;

  /// 事件根（最后一根已收盘的 4h 根）开盘时间（UTC）。
  final DateTime? barOpenTimeUtc;

  /// 事件根收盘时间（UTC）。
  final DateTime? barCloseTimeUtc;

  /// 4h 涨幅（小数，0.1291 = +12.91%）。
  final double? move;

  /// 量比（本根量 / 前 20 根均量）。
  final double? volRatio;

  /// 前 20 根累计涨幅（小数）。
  final double? prior20;

  /// 前 30 天日均成交额（USDT）。
  final double? liqUsdt;

  /// 事件根收盘价（参考入场价）。
  final double? entry;

  const RuleRDecision({
    required this.triggered,
    required this.symbol,
    this.rejectReason,
    this.barOpenTimeUtc,
    this.barCloseTimeUtc,
    this.move,
    this.volRatio,
    this.prior20,
    this.liqUsdt,
    this.entry,
  });

  /// 灾难止损：入场 × 0.83（−17%，实测 MAE 10 分位）。
  static const double stopFactor = 0.83;

  /// 48h 目标：入场 × 1.11（+11%，MFE 中位）。
  static const double targetFactor = 1.11;

  double get stopPrice => (entry ?? 0) * stopFactor;

  double get targetPrice => (entry ?? 0) * targetFactor;
}

/// 一条已推送的规则 R 观察提醒（纸面记录，只存不显示）。
///
/// 字段与 `task` 约定一致：`{symbol, barOpenTimeUtc, barCloseTimeUtc,
/// entry, stop, target, movePct, volRatio, prior20Pct, liqUsdt, pushedAt}`。
class RuleRObservation {
  final String symbol;

  /// 事件根开盘 / 收盘时间（UTC，ISO8601 存储）。
  final DateTime barOpenTimeUtc;
  final DateTime barCloseTimeUtc;

  final double entry;
  final double stop;
  final double target;

  /// 百分比数值（12.91 表示 +12.91%）。
  final double movePct;
  final double volRatio;
  final double prior20Pct;

  /// 前 30 天日均成交额（USDT）。
  final double liqUsdt;

  /// 推送时刻。
  final DateTime pushedAt;

  /// 该合约的价格最小变动单位（来自 exchangeInfo 的 PRICE_FILTER.tickSize），
  /// 仅用于通知文案的位数格式化，可为 0（未知）。
  final double tickSize;

  const RuleRObservation({
    required this.symbol,
    required this.barOpenTimeUtc,
    required this.barCloseTimeUtc,
    required this.entry,
    required this.stop,
    required this.target,
    required this.movePct,
    required this.volRatio,
    required this.prior20Pct,
    required this.liqUsdt,
    required this.pushedAt,
    this.tickSize = 0,
  });

  /// 由判定结果构造纸面记录。
  factory RuleRObservation.fromDecision(
    RuleRDecision decision, {
    required DateTime pushedAt,
    double tickSize = 0,
  }) {
    return RuleRObservation(
      symbol: decision.symbol,
      barOpenTimeUtc: decision.barOpenTimeUtc!,
      barCloseTimeUtc: decision.barCloseTimeUtc!,
      entry: decision.entry!,
      stop: decision.stopPrice,
      target: decision.targetPrice,
      movePct: decision.move! * 100,
      volRatio: decision.volRatio!,
      prior20Pct: decision.prior20! * 100,
      liqUsdt: decision.liqUsdt!,
      pushedAt: pushedAt,
      tickSize: tickSize,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'symbol': symbol,
      'barOpenTimeUtc': barOpenTimeUtc.toUtc().toIso8601String(),
      'barCloseTimeUtc': barCloseTimeUtc.toUtc().toIso8601String(),
      'entry': entry,
      'stop': stop,
      'target': target,
      'movePct': movePct,
      'volRatio': volRatio,
      'prior20Pct': prior20Pct,
      'liqUsdt': liqUsdt,
      'pushedAt': pushedAt.toUtc().toIso8601String(),
      'tickSize': tickSize,
    };
  }

  factory RuleRObservation.fromJson(Map<String, dynamic> json) {
    return RuleRObservation(
      symbol: json['symbol'] as String? ?? '',
      barOpenTimeUtc:
          DateTime.parse(json['barOpenTimeUtc'] as String).toUtc(),
      barCloseTimeUtc:
          DateTime.parse(json['barCloseTimeUtc'] as String).toUtc(),
      entry: (json['entry'] as num).toDouble(),
      stop: (json['stop'] as num).toDouble(),
      target: (json['target'] as num).toDouble(),
      movePct: (json['movePct'] as num).toDouble(),
      volRatio: (json['volRatio'] as num).toDouble(),
      prior20Pct: (json['prior20Pct'] as num).toDouble(),
      liqUsdt: (json['liqUsdt'] as num).toDouble(),
      pushedAt: DateTime.parse(json['pushedAt'] as String).toUtc(),
      tickSize: (json['tickSize'] as num?)?.toDouble() ?? 0,
    );
  }
}

/// `/fapi/v1/ticker/24hr` 里规则 R 用到的字段。
class RuleRTicker {
  final String symbol;
  final double lastPrice;
  final double lowPrice;
  final double highPrice;

  const RuleRTicker({
    required this.symbol,
    required this.lastPrice,
    required this.lowPrice,
    required this.highPrice,
  });

  factory RuleRTicker.fromJson(Map<String, dynamic> json) {
    double d(String key) => double.tryParse('${json[key] ?? ''}') ?? 0;
    return RuleRTicker(
      symbol: json['symbol'] as String? ?? '',
      lastPrice: d('lastPrice'),
      lowPrice: d('lowPrice'),
      highPrice: d('highPrice'),
    );
  }
}

/// exchangeInfo 里单个合约的格式化信息。
class RuleRSymbolFilter {
  final String symbol;

  /// PRICE_FILTER.tickSize 的原始字符串（如 "0.0001"）。
  final String tickSize;

  /// exchangeInfo 的 pricePrecision（tickSize 缺失时的兜底）。
  final int pricePrecision;

  /// 解析后的 tickSize 数值（0 表示未知）。
  final double tickSizeValue;

  const RuleRSymbolFilter({
    required this.symbol,
    required this.tickSize,
    required this.pricePrecision,
    required this.tickSizeValue,
  });

  Map<String, dynamic> toJson() => {
        'symbol': symbol,
        'tickSize': tickSize,
        'pricePrecision': pricePrecision,
        'tickSizeValue': tickSizeValue,
      };

  factory RuleRSymbolFilter.fromJson(Map<String, dynamic> json) {
    return RuleRSymbolFilter(
      symbol: json['symbol'] as String? ?? '',
      tickSize: json['tickSize'] as String? ?? '',
      pricePrecision: (json['pricePrecision'] as num?)?.toInt() ?? 0,
      tickSizeValue: (json['tickSizeValue'] as num?)?.toDouble() ?? 0,
    );
  }
}

/// 待评队列里的一个候选合约。
class RuleRPendingCandidate {
  final String symbol;

  /// 粗筛估算的 4h 涨幅（排序用，降序评估）。
  final double estMove;

  /// 已尝试评估次数（失败会重排队，最多 3 次）。
  final int attempts;

  const RuleRPendingCandidate({
    required this.symbol,
    required this.estMove,
    this.attempts = 0,
  });

  RuleRPendingCandidate withAttempt() => RuleRPendingCandidate(
        symbol: symbol,
        estMove: estMove,
        attempts: attempts + 1,
      );

  Map<String, dynamic> toJson() => {
        'symbol': symbol,
        'estMove': estMove,
        'attempts': attempts,
      };

  factory RuleRPendingCandidate.fromJson(Map<String, dynamic> json) {
    return RuleRPendingCandidate(
      symbol: json['symbol'] as String? ?? '',
      estMove: (json['estMove'] as num?)?.toDouble() ?? 0,
      attempts: (json['attempts'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 单根 4h K 线的**持久化待评队列**。
///
/// 为什么需要它：粗筛只是「必要条件超集」，冷启动（无快照）时会给出几十个候选；
/// 若按每 tick 的请求预算直接截断，排在预算之外的真正 +8% 事件会被**静默漏掉**。
/// 所以这里把本根没评完的候选落盘，后续 tick 继续评，直到队列清空
/// （或这根 bar 被下一根取代，此时放弃并记日志）。
///
/// 单轮请求预算不变（ticker 1 + ≤17 条 klines < 20），但整根 bar 的候选
/// 一定会被全部评估完 —— 代价是同一根 bar 可能跨若干 tick（每 tick 5s）。
class RuleRPendingQueue {
  /// 这根队列属于哪根 4h 根（开盘时间，UTC）。
  final DateTime barOpenTimeUtc;

  /// 还没评的候选（按 estMove 降序）。
  final List<RuleRPendingCandidate> remaining;

  /// 本根累计：候选总数 / 已评估 / 触发 / 已推送 / 失败 / 请求数。
  final int totalCandidates;
  final int evaluated;
  final int triggered;
  final int pushed;
  final int failed;
  final int requests;

  /// 本根粗筛是否走了「快照缺失」的宽松路径。
  final bool usedFallbackPrefilter;

  const RuleRPendingQueue({
    required this.barOpenTimeUtc,
    required this.remaining,
    required this.totalCandidates,
    this.evaluated = 0,
    this.triggered = 0,
    this.pushed = 0,
    this.failed = 0,
    this.requests = 0,
    this.usedFallbackPrefilter = false,
  });

  bool get isEmpty => remaining.isEmpty;

  RuleRPendingQueue copyWith({
    List<RuleRPendingCandidate>? remaining,
    int? totalCandidates,
    int? evaluated,
    int? triggered,
    int? pushed,
    int? failed,
    int? requests,
    bool? usedFallbackPrefilter,
  }) {
    return RuleRPendingQueue(
      barOpenTimeUtc: barOpenTimeUtc,
      remaining: remaining ?? this.remaining,
      totalCandidates: totalCandidates ?? this.totalCandidates,
      evaluated: evaluated ?? this.evaluated,
      triggered: triggered ?? this.triggered,
      pushed: pushed ?? this.pushed,
      failed: failed ?? this.failed,
      requests: requests ?? this.requests,
      usedFallbackPrefilter: usedFallbackPrefilter ?? this.usedFallbackPrefilter,
    );
  }

  Map<String, dynamic> toJson() => {
        'barOpenTimeUtc': barOpenTimeUtc.toUtc().toIso8601String(),
        'remaining': remaining.map((c) => c.toJson()).toList(),
        'totalCandidates': totalCandidates,
        'evaluated': evaluated,
        'triggered': triggered,
        'pushed': pushed,
        'failed': failed,
        'requests': requests,
        'usedFallbackPrefilter': usedFallbackPrefilter,
      };

  factory RuleRPendingQueue.fromJson(Map<String, dynamic> json) {
    final rawRemaining = json['remaining'];
    final remaining = <RuleRPendingCandidate>[];
    if (rawRemaining is List) {
      for (final item in rawRemaining) {
        if (item is Map) {
          remaining.add(
            RuleRPendingCandidate.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return RuleRPendingQueue(
      barOpenTimeUtc: DateTime.parse(json['barOpenTimeUtc'] as String).toUtc(),
      remaining: remaining,
      totalCandidates: (json['totalCandidates'] as num?)?.toInt() ?? 0,
      evaluated: (json['evaluated'] as num?)?.toInt() ?? 0,
      triggered: (json['triggered'] as num?)?.toInt() ?? 0,
      pushed: (json['pushed'] as num?)?.toInt() ?? 0,
      failed: (json['failed'] as num?)?.toInt() ?? 0,
      requests: (json['requests'] as num?)?.toInt() ?? 0,
      usedFallbackPrefilter:
          json['usedFallbackPrefilter'] as bool? ?? false,
    );
  }
}
