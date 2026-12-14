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

/// 待做**第一道过滤**的合约（还没拉过它的已收盘 4h 收盘价）。
///
/// [sortHint] 只用来决定检查顺序（先查更可能命中的），**绝不参与过滤**：
/// 任何用实时价做「进不进评估」的判断都会漏事件（bar 收盘后价格可能已回撤），
/// 只有「已收盘那根的收盘价」才是规则定义里的 move 分子。
class RuleRPendingSymbol {
  final String symbol;

  /// 排序提示（越大越可能命中）：`lastPrice / 24hLow - 1` 等实时量。
  /// 仅排序，不参与任何过滤。
  final double sortHint;

  /// 第一道已尝试次数（失败会留在队列里，最多 3 次）。
  final int attempts;

  const RuleRPendingSymbol({
    required this.symbol,
    required this.sortHint,
    this.attempts = 0,
  });

  RuleRPendingSymbol withAttempt() => RuleRPendingSymbol(
        symbol: symbol,
        sortHint: sortHint,
        attempts: attempts + 1,
      );

  Map<String, dynamic> toJson() => {
        'symbol': symbol,
        'sortHint': sortHint,
        'attempts': attempts,
      };

  factory RuleRPendingSymbol.fromJson(Map<String, dynamic> json) {
    return RuleRPendingSymbol(
      symbol: json['symbol'] as String? ?? '',
      sortHint: (json['sortHint'] as num?)?.toDouble() ?? 0,
      attempts: (json['attempts'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 待评队列里的一个候选合约（已通过第一道，待完整评估）。
class RuleRPendingCandidate {
  final String symbol;

  /// 第一道算出的**真实** 4h 涨幅（已收盘收盘价，不是估算），排序用。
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

/// 网络健康事件：只落在本地纸面记录里，**不做 UI**。
///
/// 用途：以后复核「那段时间是不是根本没跑」——例如代理挂了 3 小时，
/// 这里会有 `network_fail`（连续失败计数）与恢复时的 `network_ok`（带第一根补扫的 bar）。
class RuleRNetworkEvent {
  static const String typeFail = 'network_fail';
  static const String typeOk = 'network_ok';

  /// `network_fail` / `network_ok`。
  final String type;

  /// 事件时刻（UTC）。
  final DateTime atUtc;

  /// 触发瞬间的「连续失败扫描次数」。
  final int consecutiveFailures;

  /// 恢复时第一根被补扫的 4h 根（开盘时间，UTC）；失败事件为 null。
  final DateTime? barOpenTimeUtc;

  /// 附加说明（错误摘要等）。
  final String? detail;

  const RuleRNetworkEvent({
    required this.type,
    required this.atUtc,
    this.consecutiveFailures = 0,
    this.barOpenTimeUtc,
    this.detail,
  });

  bool get isFailure => type == typeFail;

  Map<String, dynamic> toJson() => {
        'type': type,
        'atUtc': atUtc.toUtc().toIso8601String(),
        'consecutiveFailures': consecutiveFailures,
        if (barOpenTimeUtc != null)
          'barOpenTimeUtc': barOpenTimeUtc!.toUtc().toIso8601String(),
        if (detail != null) 'detail': detail,
      };

  factory RuleRNetworkEvent.fromJson(Map<String, dynamic> json) {
    final rawAt = json['atUtc'];
    final rawBar = json['barOpenTimeUtc'];
    return RuleRNetworkEvent(
      type: (json['type'] as String?) ?? typeFail,
      atUtc: rawAt is String
          ? DateTime.parse(rawAt).toUtc()
          : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      consecutiveFailures:
          (json['consecutiveFailures'] as num?)?.toInt() ?? 0,
      barOpenTimeUtc:
          rawBar is String ? DateTime.parse(rawBar).toUtc() : null,
      detail: json['detail'] as String?,
    );
  }
}

/// 最近一次扫描的摘要（只存一条，给「运行状态」小节展示 + 复核用）。
class RuleRLastScan {
  /// 本次扫描针对的 4h 根（开盘时间，UTC）。
  final DateTime barOpenTimeUtc;

  /// 扫描发生的时刻（UTC）。
  final DateTime atUtc;

  /// `start` / `continue` / `skip-window`。
  final String phase;

  /// 本根是否已经扫完（false = 还有待评队列，会继续）。
  final bool completed;

  /// 这次是不是系统闹钟叫醒的（原生写的唤醒标记）。
  final bool wasAlarmWake;

  /// 闹钟类型是 `boundary` 还是 `retry`（仅 [wasAlarmWake] 时有意义）。
  final bool isBoundary;

  final int symbolsTotal;
  final int symbolsChecked;
  final int candidates;
  final int evaluated;
  final int triggered;
  final int pushed;
  final int failed;
  final int requests;

  /// 本次是否判定网络不可用。
  final bool networkDown;

  /// **最近一次成功拿到数据**的时刻（历史上一直保留，直到下一次成功）。
  final DateTime? lastSuccessAtUtc;

  const RuleRLastScan({
    required this.barOpenTimeUtc,
    required this.atUtc,
    this.phase = 'start',
    this.completed = false,
    this.wasAlarmWake = false,
    this.isBoundary = false,
    this.symbolsTotal = 0,
    this.symbolsChecked = 0,
    this.candidates = 0,
    this.evaluated = 0,
    this.triggered = 0,
    this.pushed = 0,
    this.failed = 0,
    this.requests = 0,
    this.networkDown = false,
    this.lastSuccessAtUtc,
  });

  Map<String, dynamic> toJson() => {
        'barOpenTimeUtc': barOpenTimeUtc.toUtc().toIso8601String(),
        'atUtc': atUtc.toUtc().toIso8601String(),
        'phase': phase,
        'completed': completed,
        'wasAlarmWake': wasAlarmWake,
        'isBoundary': isBoundary,
        'symbolsTotal': symbolsTotal,
        'symbolsChecked': symbolsChecked,
        'candidates': candidates,
        'evaluated': evaluated,
        'triggered': triggered,
        'pushed': pushed,
        'failed': failed,
        'requests': requests,
        'networkDown': networkDown,
        if (lastSuccessAtUtc != null)
          'lastSuccessAtUtc': lastSuccessAtUtc!.toUtc().toIso8601String(),
      };

  factory RuleRLastScan.fromJson(Map<String, dynamic> json) {
    DateTime? parse(String? raw) =>
        raw == null ? null : DateTime.tryParse(raw)?.toUtc();
    final bar = parse(json['barOpenTimeUtc'] as String?);
    final at = parse(json['atUtc'] as String?);
    return RuleRLastScan(
      barOpenTimeUtc: bar ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      atUtc: at ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      phase: (json['phase'] as String?) ?? 'start',
      completed: json['completed'] == true,
      wasAlarmWake: json['wasAlarmWake'] == true,
      isBoundary: json['isBoundary'] == true,
      symbolsTotal: (json['symbolsTotal'] as num?)?.toInt() ?? 0,
      symbolsChecked: (json['symbolsChecked'] as num?)?.toInt() ?? 0,
      candidates: (json['candidates'] as num?)?.toInt() ?? 0,
      evaluated: (json['evaluated'] as num?)?.toInt() ?? 0,
      triggered: (json['triggered'] as num?)?.toInt() ?? 0,
      pushed: (json['pushed'] as num?)?.toInt() ?? 0,
      failed: (json['failed'] as num?)?.toInt() ?? 0,
      requests: (json['requests'] as num?)?.toInt() ?? 0,
      networkDown: json['networkDown'] == true,
      lastSuccessAtUtc: parse(json['lastSuccessAtUtc'] as String?),
    );
  }
}

/// 单根 4h K 线的**持久化待评队列**（两阶段）。
///
/// 阶段 A（[pendingSymbols]）：逐合约拉 `klines?interval=4h&limit=3`，
/// 用**已收盘那根的收盘价**算 `move = close(B)/close(B-1) - 1`，`≥8%` 才进阶段 B。
/// 这一步不做任何「实时价 vs 某基准」的估算 —— 口径与规则定义完全一致。
///
/// 阶段 B（[remaining]）：对候选拉 `klines?limit=182`（weight 2）算量比 / prior20 / liq。
///
/// 宇宙有 500+ 个合约，一次算不完：跨 tick 继续，队列清空才推进 `lastScannedBar`，
/// 所以**不会因为预算截断而漏掉事件**（这是 2026-12-13 真机复现的假阴性修复）。
class RuleRPendingQueue {
  /// 这根队列属于哪根 4h 根（开盘时间，UTC）。
  final DateTime barOpenTimeUtc;

  /// 阶段 A 还没检查的合约（按 sortHint 降序）。
  final List<RuleRPendingSymbol> pendingSymbols;

  /// 阶段 B 待完整评估的候选（按 estMove 降序）。
  final List<RuleRPendingCandidate> remaining;

  /// 本根宇宙大小 / 第一道已完成 / 第一道失败。
  final int totalSymbols;
  final int symbolsChecked;
  final int symbolsFailed;

  /// 本根累计：通过第一道 / 完整评估 / 触发 / 已推送 / 失败 / 请求数。
  final int candidates;
  final int evaluated;
  final int triggered;
  final int pushed;
  final int failed;
  final int requests;

  /// 上次落盘的 lastPrice 快照采集时刻距上一根收盘的秒数。
  ///
  /// **非边界快照（> [boundarySnapshotMaxAgeSeconds]）不算数**：真机 2026-12-13
  /// 的假阴性就是拿「bar 中间时刻」的快照当基准造成的。现在快照只用于排序，
  /// 但输出里保留这个标记，避免再次把「补扫落下的快照」当成边界基准。
  final int? snapshotAgeSeconds;

  /// 边界快照的判定上限：收盘后 60–120s 内采集才算（含首尾）。
  static const int boundarySnapshotMinAgeSeconds = 60;
  static const int boundarySnapshotMaxAgeSeconds = 120;

  const RuleRPendingQueue({
    required this.barOpenTimeUtc,
    required this.pendingSymbols,
    this.remaining = const [],
    required this.totalSymbols,
    this.symbolsChecked = 0,
    this.symbolsFailed = 0,
    this.candidates = 0,
    this.evaluated = 0,
    this.triggered = 0,
    this.pushed = 0,
    this.failed = 0,
    this.requests = 0,
    this.snapshotAgeSeconds,
  });

  /// 全部评完（阶段 A 清空 + 阶段 B 清空）。
  bool get isEmpty => pendingSymbols.isEmpty && remaining.isEmpty;

  /// 阶段 A 是否已跑完（之后每个 tick 的预算全部给阶段 B）。
  bool get stageADone => pendingSymbols.isEmpty;

  /// 上次快照是否是「边界快照」（收盘后 60–120s 内采集）。
  bool get snapshotIsBoundary {
    final age = snapshotAgeSeconds;
    if (age == null) return false;
    return age >= boundarySnapshotMinAgeSeconds &&
        age <= boundarySnapshotMaxAgeSeconds;
  }

  RuleRPendingQueue copyWith({
    List<RuleRPendingSymbol>? pendingSymbols,
    List<RuleRPendingCandidate>? remaining,
    int? totalSymbols,
    int? symbolsChecked,
    int? symbolsFailed,
    int? candidates,
    int? evaluated,
    int? triggered,
    int? pushed,
    int? failed,
    int? requests,
    int? snapshotAgeSeconds,
  }) {
    return RuleRPendingQueue(
      barOpenTimeUtc: barOpenTimeUtc,
      pendingSymbols: pendingSymbols ?? this.pendingSymbols,
      remaining: remaining ?? this.remaining,
      totalSymbols: totalSymbols ?? this.totalSymbols,
      symbolsChecked: symbolsChecked ?? this.symbolsChecked,
      symbolsFailed: symbolsFailed ?? this.symbolsFailed,
      candidates: candidates ?? this.candidates,
      evaluated: evaluated ?? this.evaluated,
      triggered: triggered ?? this.triggered,
      pushed: pushed ?? this.pushed,
      failed: failed ?? this.failed,
      requests: requests ?? this.requests,
      snapshotAgeSeconds: snapshotAgeSeconds ?? this.snapshotAgeSeconds,
    );
  }

  Map<String, dynamic> toJson() => {
        'barOpenTimeUtc': barOpenTimeUtc.toUtc().toIso8601String(),
        'pendingSymbols': pendingSymbols.map((s) => s.toJson()).toList(),
        'remaining': remaining.map((c) => c.toJson()).toList(),
        'totalSymbols': totalSymbols,
        'symbolsChecked': symbolsChecked,
        'symbolsFailed': symbolsFailed,
        'candidates': candidates,
        'evaluated': evaluated,
        'triggered': triggered,
        'pushed': pushed,
        'failed': failed,
        'requests': requests,
        'snapshotAgeSeconds': snapshotAgeSeconds,
      };

  factory RuleRPendingQueue.fromJson(Map<String, dynamic> json) {
    final rawSymbols = json['pendingSymbols'];
    final pendingSymbols = <RuleRPendingSymbol>[];
    if (rawSymbols is List) {
      for (final item in rawSymbols) {
        if (item is Map) {
          pendingSymbols.add(
            RuleRPendingSymbol.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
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
      pendingSymbols: pendingSymbols,
      remaining: remaining,
      totalSymbols: (json['totalSymbols'] as num?)?.toInt() ?? 0,
      symbolsChecked: (json['symbolsChecked'] as num?)?.toInt() ?? 0,
      symbolsFailed: (json['symbolsFailed'] as num?)?.toInt() ?? 0,
      candidates: (json['candidates'] as num?)?.toInt() ?? 0,
      evaluated: (json['evaluated'] as num?)?.toInt() ?? 0,
      triggered: (json['triggered'] as num?)?.toInt() ?? 0,
      pushed: (json['pushed'] as num?)?.toInt() ?? 0,
      failed: (json['failed'] as num?)?.toInt() ?? 0,
      requests: (json['requests'] as num?)?.toInt() ?? 0,
      snapshotAgeSeconds: (json['snapshotAgeSeconds'] as num?)?.toInt(),
    );
  }
}
