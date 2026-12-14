import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_detector.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

/// 单次扫描（一个 tick）的结果。
///
/// 字段语义：`symbolsChecked/candidates/evaluated/triggered/pushed/failed` 是
/// **本根 4h 的累计**，`requests` 是**本次 tick** 花掉的 HTTP 请求数，
/// `pendingRemaining` 是本次结束后还没做完的工作量（>0 表示下一个 tick 会继续）。
class RuleRScanOutcome {
  /// 本次扫描针对的 4h 根开盘时间（UTC）；跳过时为 null。
  final DateTime? barOpenTimeUtc;

  /// 本次动作：`start` / `continue` / `skip` / `skip-window`。
  final String phase;

  /// 当前所处阶段：`A`（逐合约算真实 move）/ `B`（完整评估候选）/ `done`。
  final String stage;

  /// 本根宇宙大小。
  final int symbolsTotal;

  /// 第一道已完成检查的合约数（累计）。
  final int symbolsChecked;

  /// 第一道连续失败到上限的合约数（累计）。
  final int symbolsFailed;

  /// 通过第一道（真实 move ≥ 8%）的候选数（累计）。
  final int candidates;

  /// 完整评估过的候选数（累计）。
  final int evaluated;

  /// 判定触发数（累计）。
  final int triggered;

  /// 推送成功数（累计）。
  final int pushed;

  /// 本次结束后队列里还剩多少工作（合约 + 候选）。
  final int queued;

  /// 同 [queued]，语义化别名（0 = 本根全部做完）。
  final int pendingRemaining;

  /// 完整评估失败（重试到上限）的候选数（累计）。
  final int failed;

  /// 本次 tick 发起的 HTTP 请求数。
  final int requests;

  /// 本次 tick 成功 / 失败的请求数（用于网络健康判定）。
  final int requestsOk;
  final int requestsFailed;

  /// 本次扫描是否判定「网络不可用」（连续多次全失败 → 中止本 tick、保留队列）。
  final bool networkDown;

  /// 上次快照采集时刻距上一根收盘的秒数（null = 没有/无法判断）。
  final int? snapshotAgeSeconds;

  /// 上次快照是否是边界快照（收盘后 60–120s 内采集）。
  final bool snapshotIsBoundary;

  /// 本根是否已全部做完（决定是否推进「上次已扫 bar」）。
  final bool completed;

  /// 未完成/跳过原因。
  final String? skipReason;

  const RuleRScanOutcome({
    this.barOpenTimeUtc,
    this.phase = 'start',
    this.stage = 'A',
    this.symbolsTotal = 0,
    this.symbolsChecked = 0,
    this.symbolsFailed = 0,
    this.candidates = 0,
    this.evaluated = 0,
    this.triggered = 0,
    this.pushed = 0,
    this.queued = 0,
    this.pendingRemaining = 0,
    this.failed = 0,
    this.requests = 0,
    this.requestsOk = 0,
    this.requestsFailed = 0,
    this.networkDown = false,
    this.snapshotAgeSeconds,
    this.snapshotIsBoundary = false,
    this.completed = false,
    this.skipReason,
  });

  @override
  String toString() =>
      'RuleRScanOutcome(phase=$phase, stage=$stage, bar=$barOpenTimeUtc, '
      'universe=$symbolsTotal, checked=$symbolsChecked, '
      'candidates=$candidates, evaluated=$evaluated, triggered=$triggered, '
      'pushed=$pushed, queued=$queued, pendingRemaining=$pendingRemaining, '
      'failed=$failed, symbolsFailed=$symbolsFailed, requests=$requests, '
      'ok=$requestsOk, reqFailed=$requestsFailed, networkDown=$networkDown, '
      'snapshotAge=${snapshotAgeSeconds}s, boundary=$snapshotIsBoundary, '
      'completed=$completed, skip=$skipReason)';
}

/// 一个 tick 里某一阶段的结果。
class _StageResult {
  final RuleRPendingQueue queue;
  final int requests;

  /// 本次真正尝试过的合约（用于「同一 tick 内不重复重试」）。
  final List<String> attempted;

  /// 成功 / 失败请求数（网络健康判定用）。
  final int okRequests;
  final int failedRequests;

  /// 本次是否因「连续全失败」被中止（网络不可用）。
  final bool networkDown;

  const _StageResult(
    this.queue,
    this.requests,
    this.attempted, {
    this.okRequests = 0,
    this.failedRequests = 0,
    this.networkDown = false,
  });
}

/// 规则 R 扫描器（两阶段：真实收盘价粗筛 → 候选完整评估）。
///
/// ## 为什么第一道必须用「已收盘那根的收盘价」
/// 历史实现用「上一根收盘后落盘的 lastPrice 快照」当基准做 `live/baseline − 1 ≥ 6%`
/// 的估算粗筛。这只在「每次扫描都正好在收盘后 90s」时成立：
/// - 冷启动 / 补扫 / 漏扫一次，快照就是 **bar 中间时刻**的价格；
/// - 拿它当基准，等于只算「从中间时刻到收盘」那一小段的涨幅。
///
/// 真机 2026-12-13 就是这样漏掉事件的：`bar=00:00Z` 的自然边界扫描
/// （快照路径，`fallback=false`）报 `candidates=0`，而 26 分钟后同一根 bar
/// 用宽松路径扫出 58 个候选，里面有真实 +8.91% 的 TNSRUSDT。
/// 所以现在：
/// - 第一道逐合约拉 `klines?interval=4h&limit=3`（weight **1**），
///   用**已收盘那根的收盘价**算 `move = close(B)/close(B−1) − 1`；
///   口径与规则定义完全一致，没有任何估算；
/// - 第二道只对通过第一道的候选拉 `klines?limit=182`（weight 2）算量比 / prior20 / liq。
///
/// ## 实时价只能排序，不能过滤
/// 「事件成立就一定通过」的过滤条件必须能证明蕴含关系。用 live lastPrice
/// 做比较做不到：bar 收盘 93 秒后价格回撤就可能跌破任何用实时价算出来的下界。
/// 所以 ticker/24hr 与快照现在**只用于决定检查顺序**（[RuleRPendingSymbol.sortHint]），
/// 一个合约都不会因为排序提示低而被跳过。
///
/// ## 请求预算（weight 口径）
/// fapi `/fapi/v1/klines` 的 weight 按 limit 分档：`<100 → 1`、`100–499 → 2`、
/// `500–999 → 5`、`≥1000 → 10`。所以：
/// - 第一道 `limit=3` → weight **1**/合约；宇宙 ~522 个 → **weight 522**，
///   是 fapi `2400 weight/min/IP` 的 **22%**，响应体每次只有两根 K 线（几百字节），
///   全市场约 200–400KB；
/// - 第二道 `limit=182` → weight **2**/候选；
/// - `ticker/24hr` → weight 40（**每根 bar 1 次，只用于排序**，失败不致命）；
/// - `exchangeInfo` → weight 1（每天 1 次）。
///
/// 单 tick 上限 [maxRequestsPerTick]（默认 105）：宇宙 522 个约 6 个 tick（~30s）
/// 跑完，仍在同一根 4h 内。同一根 bar 跨 tick 的进度落在
/// [RuleRStore.keyPendingQueue]，**队列清空才推进 lastScannedBar**。
class RuleRScanner {
  final RuleRDataSource dataSource;
  final RuleRStore store;
  final RuleRNotifier notifier;
  final RuleRParams params;
  final RuleRDetector _detector;

  /// 第一道（真实收盘价 move）的 klines 根数。
  ///
  /// 3 根足够：正常时刻返回 `[B−1, B, 正在走的那根]`；恰好在新根刚开
  /// （还没出现未收盘根）时返回 `[B−2, B−1, B]`。两种情况下事件根都在里面。
  /// 且 `limit < 100` → fapi weight = 1。
  static const int stageAKlinesLimit = 3;

  /// 第二道（完整指标）的 klines 根数：30 天 × 6 根/天 + 指标窗口 + 事件根 + 未收盘根。
  /// `100 ≤ limit < 500` → fapi weight = 2。
  static const int stageBKlinesLimit = 182;

  /// 每个 tick 的 HTTP 请求预算（第一道 + 第二道合计）。
  final int maxRequestsPerTick;

  /// 第一道还没跑完时，每个 tick 给第二道预留的请求数（让早期候选尽快出结论）。
  final int stageBReservedRequests;

  /// 第一道/第二道的并发送批大小与批间间隔（对 fapi 温柔一点）。
  final int stageABatchSize;
  final int batchSize;
  final Duration batchDelay;

  /// 单个合约/候选最多尝试次数（失败会留在队列里，超过才计 failed）。
  static const int maxAttempts = 3;

  /// 第一道「连续多少个请求全失败且零成功」就判定网络不可用并中止本 tick。
  ///
  /// 判据刻意要求「零成功」：只要有一个请求成功，就说明网络是通的，
  /// 单合约 404/维护不该被记成网络故障。
  static const int networkFailureThreshold = 8;

  RuleRScanner({
    required this.dataSource,
    required this.store,
    required this.notifier,
    this.params = const RuleRParams(),
    this.maxRequestsPerTick = 105,
    this.stageBReservedRequests = 12,
    this.stageABatchSize = 8,
    this.batchSize = 4,
    this.batchDelay = const Duration(milliseconds: 100),
    RuleRDetector? detector,
  }) : _detector = detector ?? RuleRDetector(params: params);

  /// 执行一次扫描动作：开始扫一根新 bar，或继续上一 tick 没做完的队列。
  ///
  /// [force] 仅供「立即自检」用：跳过「该 4h 根已扫描过」这道去重，
  /// 其余（待评队列、冷却、网络判定）行为不变 —— 不存在第二套扫描路径。
  Future<RuleRScanOutcome> scanOnce({
    required DateTime nowUtc,
    bool force = false,
  }) async {
    final now = nowUtc.toUtc();
    final barOpen = RuleRTime.lastClosedBarOpen(now);

    // ── A. 有待评队列？同一根继续，跨根放弃（并打日志）──────
    final pending = await store.readPendingQueue();
    if (pending != null) {
      if (pending.barOpenTimeUtc.isAtSameMomentAs(barOpen)) {
        debugPrint('[RuleR] 继续扫描 bar=${barOpen.toIso8601String()} '
            '阶段${pending.stageADone ? 'B' : 'A'}：'
            '剩余 ${pending.pendingSymbols.length} 个合约 + '
            '${pending.remaining.length} 个候选'
            '（本根已检查 ${pending.symbolsChecked}/${pending.totalSymbols}、'
            '已评估 ${pending.evaluated}/${pending.candidates}）');
        return _drain(now: now, queue: pending, phase: 'continue');
      }
      debugPrint('[RuleR] ⚠ 放弃上一根的待评队列 '
          '(bar=${pending.barOpenTimeUtc.toIso8601String()}, '
          '剩余 ${pending.pendingSymbols.length} 个合约 + '
          '${pending.remaining.length} 个候选，'
          '已检查 ${pending.symbolsChecked}/${pending.totalSymbols})：'
          '已经跨到新根 ${barOpen.toIso8601String()}');
      await store.clearPendingQueue();
    }

    // ── B. 同一根已扫完 ───────────────────────────────────
    final lastScanned = await store.readLastScannedBar();
    if (!force && lastScanned != null && !lastScanned.isBefore(barOpen)) {
      return RuleRScanOutcome(
        phase: 'skip',
        barOpenTimeUtc: barOpen,
        skipReason: '该 4h 根已扫描过',
      );
    }

    return _start(now: now, barOpen: barOpen);
  }

  /// 开始扫一根新 bar：宇宙 + 排序提示 → 建队列 → 立刻抽一个 tick 的量。
  Future<RuleRScanOutcome> _start({
    required DateTime now,
    required DateTime barOpen,
  }) async {
    var requests = 0;

    // 剔除窗口（16:00 / 20:00 UTC 那两根）不提醒：直接跳过评估，省掉 500+ 请求。
    if (params.excludedBarOpenHoursUtc.contains(barOpen.hour)) {
      final queue = RuleRPendingQueue(
        barOpenTimeUtc: barOpen,
        pendingSymbols: const [],
        totalSymbols: 0,
      );
      debugPrint('[RuleR] 本根 open hour=${barOpen.hour}Z 属于剔除窗口'
          '（不提醒 16–24 UTC），跳过评估');
      return _finish(
        queue: queue,
        phase: 'skip-window',
        notes: '剔除窗口，未发任何请求',
        universeCount: 0,
        requestsThisTick: 0,
      );
    }

    // ── 1. 宇宙 + tickSize（每天缓存一次）──────────────────
    var info = await store.readFreshExchangeInfo(now);
    var exchangeInfoFailed = false;
    if (info == null) {
      try {
        final filters = await dataSource.fetchExchangeInfo();
        requests++;
        info = RuleRExchangeInfo(savedAtUtc: now, filters: filters);
        await store.writeExchangeInfo(info);
      } catch (e) {
        exchangeInfoFailed = true;
        debugPrint('[RuleR] exchangeInfo 获取失败: $e');
      }
    }
    if (info == null || info.filters.isEmpty) {
      // 连宇宙都拿不到（且没有缓存）→ 这本身就是网络不可用，必须计入失败计数，
      // 否则「冷启动 + 断网」会一直静默跳过，永远弹不出「观察提醒暂停」。
      return RuleRScanOutcome(
        phase: 'start',
        barOpenTimeUtc: barOpen,
        requests: requests + (exchangeInfoFailed ? 1 : 0),
        requestsFailed: exchangeInfoFailed ? 1 : 0,
        networkDown: exchangeInfoFailed,
        skipReason: '宇宙（exchangeInfo）不可用',
      );
    }
    final universe = info.filters;

    // ── 2. ticker/24hr：**只用于排序**，失败不影响扫描 ──────
    final tickers = <String, RuleRTicker>{};
    try {
      final list = await dataSource.fetchTickers24h();
      requests++;
      for (final t in list) {
        if (t.lastPrice <= 0 || !universe.containsKey(t.symbol)) continue;
        tickers[t.symbol] = t;
      }
    } catch (e) {
      debugPrint('[RuleR] ticker/24hr 获取失败（只影响排序顺序，不跳过扫描）: $e');
    }

    // ── 3. 上一份快照只用来判断「是不是边界快照」+ 排序 ─────
    final prevBarOpen = barOpen.subtract(RuleRTime.barDuration);
    final prevBarClose = barOpen; // 上一根的收盘时刻 == 本根的开盘时刻
    final prevSnapshot = await store.readSnapshot();
    final snapshotAge = (prevSnapshot != null &&
            prevSnapshot.barOpenTimeUtc.isAtSameMomentAs(prevBarOpen))
        ? prevSnapshot.ageSecondsSince(prevBarClose)
        : null;
    if (snapshotAge != null) {
      final boundary = snapshotAge >=
              RuleRPendingQueue.boundarySnapshotMinAgeSeconds &&
          snapshotAge <= RuleRPendingQueue.boundarySnapshotMaxAgeSeconds;
      debugPrint('[RuleR] 上次快照采集于上一根收盘后 ${snapshotAge}s'
          '（${boundary ? '边界快照' : '非边界快照，只当排序提示，不参与过滤'}）');
    }

    // 本次落盘快照供下一根排序用（记录采集时刻，便于下次判断边界性）
    final snapshotPrices = <String, double>{
      for (final e in tickers.entries) e.key: e.value.lastPrice,
    };
    if (snapshotPrices.isNotEmpty) {
      try {
        await store.writeSnapshot(RuleRSnapshot(
          barOpenTimeUtc: barOpen,
          prices: snapshotPrices,
          capturedAtUtc: now,
        ));
      } catch (e) {
        debugPrint('[RuleR] 写快照失败（不影响扫描）: $e');
      }
    }

    // ── 4. 全宇宙入队；唯一允许的排除是「24h 内已提醒过」────
    // 冷却排除是**可证明安全**的：规则本身规定同合约 24h 只提醒一次，
    // 排除它不可能漏掉任何「本应提醒」的事件（与用实时价做过滤有本质区别）。
    final cooldowns = await store.readCooldowns();
    var cooledDown = 0;
    final pendingSymbols = <RuleRPendingSymbol>[];
    for (final symbol in universe.keys) {
      final lastAlert = cooldowns[symbol];
      if (lastAlert != null && now.difference(lastAlert) < params.cooldown) {
        cooledDown++;
        continue;
      }
      final t = tickers[symbol];
      var hint = 0.0;
      if (t != null && t.lowPrice > 0) {
        // 只排序：离 24h 低点越远，越可能在最近一根里暴涨
        hint = t.lastPrice / t.lowPrice - 1;
      }
      // 快照差值（有时才用）：从上次扫描到现在涨得多，排前面
      final base = prevSnapshot?.prices[symbol];
      if (t != null && base != null && base > 0) {
        hint = math.max(hint, t.lastPrice / base - 1);
      }
      pendingSymbols.add(RuleRPendingSymbol(symbol: symbol, sortHint: hint));
    }
    pendingSymbols.sort((a, b) => b.sortHint.compareTo(a.sortHint));

    final queue = RuleRPendingQueue(
      barOpenTimeUtc: barOpen,
      pendingSymbols: pendingSymbols,
      totalSymbols: pendingSymbols.length,
      requests: requests,
      snapshotAgeSeconds: snapshotAge,
    );

    debugPrint('[RuleR] 开始评估 bar=${barOpen.toIso8601String()}：'
        '宇宙 ${universe.length} 个合约（冷却剔除 $cooledDown 个 → 待检查 '
        '${pendingSymbols.length} 个），'
        '第一道逐合约拉 limit=$stageAKlinesLimit 的真实收盘价'
        '（weight 1/个），'
        '单 tick 预算 $maxRequestsPerTick 请求；'
        '快照年龄=${snapshotAge?.toString() ?? '无'}s');

    return _drain(
      now: now,
      queue: queue,
      phase: 'start',
      requestsBeforeBatch: requests,
    );
  }

  /// 按预算推进队列：先第一道，剩余额度给第二道。
  Future<RuleRScanOutcome> _drain({
    required DateTime now,
    required RuleRPendingQueue queue,
    required String phase,
    int requestsBeforeBatch = 0,
  }) async {
    // 先把队列落盘：进程在本 tick 中途被杀也不会丢进度
    await store.writePendingQueue(queue);

    var q = queue;
    // requestsBeforeBatch 也要算进本 tick 的预算（ticker / exchangeInfo 是真实请求）
    var requestsThisTick = requestsBeforeBatch;
    final budget = maxRequestsPerTick;

    // 同一根 bar 跨 tick 继续时也要重读冷却表：
    // 上一次 tick 可能刚推过某合约，同一根里不该再推第二次。
    final cooldowns = await store.readCooldowns();
    final universe = (await store.readExchangeInfo())?.filters ?? {};

    // 同一 tick 内每个合约/候选最多试一次：失败的重试留给下一个 tick（5s 后），
    // 否则一次网络抖动会在 1 秒内烧掉全部 3 次重试。
    // 两个阶段分开计（第一道试过的合约，第二道仍要评估）。
    final attemptedA = <String>{};
    final attemptedB = <String>{};

    // 网络健康：本 tick 成功 / 失败的请求数，以及「连续全失败」判定
    var okTotal = 0;
    var failedTotal = 0;
    var networkDown = false;

    while (requestsThisTick < budget && !q.isEmpty) {
      var progressed = false;

      // 第一道优先；第二道有候选时按 stageBReservedRequests 预留额度
      final budgetLeft = budget - requestsThisTick;
      if (!q.stageADone && budgetLeft > 0) {
        final reserve = q.remaining.isEmpty
            ? 0
            : math.min(stageBReservedRequests, budgetLeft);
        final quota = budgetLeft - reserve;
        if (quota > 0) {
          final r = await _stageA(
            queue: q,
            quota: quota,
            now: now,
            attempted: attemptedA,
          );
          q = r.queue;
          requestsThisTick += r.requests;
          attemptedA.addAll(r.attempted);
          okTotal += r.okRequests;
          failedTotal += r.failedRequests;
          networkDown = r.networkDown;
          progressed = r.attempted.isNotEmpty;
        }
      }

      // 网络判定不可用：本 tick 直接收工（队列已保留，等 10 分钟重试闹钟）
      if (networkDown) break;

      // 第一道没得做（或已跑完）：用剩余预算做第二道
      if (!progressed &&
          q.remaining.isNotEmpty &&
          requestsThisTick < budget) {
        final r = await _stageB(
          queue: q,
          quota: budget - requestsThisTick,
          now: now,
          cooldowns: cooldowns,
          universe: universe,
          attempted: attemptedB,
        );
        q = r.queue;
        requestsThisTick += r.requests;
        attemptedB.addAll(r.attempted);
        okTotal += r.okRequests;
        failedTotal += r.failedRequests;
        progressed = r.attempted.isNotEmpty;
      }

      // 本 tick 没有可推进的工作（剩下的都在等下一 tick 重试）
      if (!progressed) break;
    }

    final drained = q.copyWith(requests: q.requests + requestsThisTick);
    final stage = drained.stageADone
        ? (drained.remaining.isEmpty ? 'done' : 'B')
        : 'A';

    if (drained.isEmpty) {
      return _finish(
        queue: drained,
        phase: phase,
        notes: '第一道 ${drained.symbolsChecked}/${drained.totalSymbols} 全部检查完，'
            '候选 ${drained.candidates} 个全部评估完',
        universeCount: drained.totalSymbols,
        requestsThisTick: requestsThisTick,
        requestsOk: okTotal,
        requestsFailed: failedTotal,
        networkDown: networkDown,
      );
    }

    // 还没做完：落盘，等下一个 tick 继续（不丢）
    await store.writePendingQueue(drained);
    final outcome = RuleRScanOutcome(
      barOpenTimeUtc: drained.barOpenTimeUtc,
      phase: phase,
      stage: stage,
      symbolsTotal: drained.totalSymbols,
      symbolsChecked: drained.symbolsChecked,
      symbolsFailed: drained.symbolsFailed,
      candidates: drained.candidates,
      evaluated: drained.evaluated,
      triggered: drained.triggered,
      pushed: drained.pushed,
      queued: drained.pendingSymbols.length + drained.remaining.length,
      pendingRemaining: drained.pendingSymbols.length + drained.remaining.length,
      failed: drained.failed,
      requests: requestsThisTick,
      requestsOk: okTotal,
      requestsFailed: failedTotal,
      networkDown: networkDown,
      snapshotAgeSeconds: drained.snapshotAgeSeconds,
      snapshotIsBoundary: drained.snapshotIsBoundary,
      completed: false,
    );
    debugPrint('[RuleR] 本 tick 结束（下一 tick 继续）：$outcome');
    return outcome;
  }

  /// 第一道：逐合约拉 `limit=3`，用**已收盘那根**的收盘价算真实 move。
  Future<_StageResult> _stageA({
    required RuleRPendingQueue queue,
    required int quota,
    required DateTime now,
    Set<String> attempted = const {},
  }) async {
    // 本 tick 已经试过的合约跳过（失败重试留给下一个 tick）
    final eligible = queue.pendingSymbols
        .where((s) => !attempted.contains(s.symbol))
        .toList();
    final take = math.min(quota, eligible.length);
    final batch = eligible.take(take).toList();

    final found = <RuleRPendingCandidate>[];
    final requeue = <RuleRPendingSymbol>[];

    var checked = 0;
    var symbolsFailed = 0;
    var requests = 0;
    var okRequests = 0;
    var failedRequests = 0;
    var consecutiveFailures = 0;
    var networkDown = false;
    // 本 tick 真正发过请求的合约（中止时要用它算「还没试过的」）
    final attemptedNow = <String>{};
    final barOpen = queue.barOpenTimeUtc;

    for (var i = 0; i < batch.length; i += stageABatchSize) {
      final chunk = batch.skip(i).take(stageABatchSize).toList();
      final results = await Future.wait(chunk.map((s) async {
        try {
          final bars = await dataSource.fetch4hKlines(
            s.symbol,
            limit: stageAKlinesLimit,
          );
          return (symbol: s, bars: bars, error: null);
        } catch (err) {
          return (symbol: s, bars: const <RuleRBar>[], error: err);
        }
      }));

      for (final r in results) {
        requests++; // 失败也算一次请求
        attemptedNow.add(r.symbol.symbol);
        if (r.error != null) {
          failedRequests++;
          consecutiveFailures++;
          final retried = r.symbol.withAttempt();
          if (retried.attempts < maxAttempts) {
            requeue.add(retried);
            debugPrint('[RuleR] ${r.symbol.symbol} 第一道取数失败'
                '（第 ${retried.attempts}/$maxAttempts 次），留在队列重试: ${r.error}');
          } else {
            symbolsFailed++;
            debugPrint('[RuleR] ${r.symbol.symbol} 第一道连续 $maxAttempts 次失败，'
                '计入 symbolsFailed（这个合约本根没有结论）');
          }
          continue;
        }

        okRequests++;
        consecutiveFailures = 0;
        checked++;
        final move = _detector.closedMove(
          bars: r.bars,
          barOpenUtc: barOpen,
          nowUtc: now,
        );
        if (move == null) {
          // 数据不足 → 不确定 → 送进完整评估（保守，绝不当成「不通过」）
          found.add(RuleRPendingCandidate(symbol: r.symbol.symbol, estMove: 0));
          if (kDebugMode) {
            debugPrint('[RuleR] ${r.symbol.symbol} 第一道数据不足，'
                '按「不确定」送入完整评估');
          }
          continue;
        }
        if (move * 100 >= params.minMovePct - 1e-9) {
          found.add(RuleRPendingCandidate(
            symbol: r.symbol.symbol,
            estMove: move,
          ));
        }
      }

      // 连续全失败 → 判定网络不可用，中止本 tick（队列保留，别把整根拖成 522 次超时）
      if (okRequests == 0 && consecutiveFailures >= networkFailureThreshold) {
        networkDown = true;
        debugPrint('[RuleR] ⚠ 第一道连续 $consecutiveFailures 个请求全失败'
            '（成功 0 个），判定网络不可用 → 本 tick 中止，队列保留等重试');
        break;
      }

      if (i + stageABatchSize < batch.length && batchDelay > Duration.zero) {
        await Future<void>.delayed(batchDelay);
      }
    }

    // 没发过请求的合约原样留在队列里（含被中止的那部分，不能丢）
    final rest = queue.pendingSymbols
        .where((s) => !attemptedNow.contains(s.symbol))
        .toList();

    // 候选按真实涨幅降序；剩余合约保持原顺序，失败的排到最后
    final nextRemaining = <RuleRPendingCandidate>[...queue.remaining, ...found]
      ..sort((a, b) => b.estMove.compareTo(a.estMove));

    return _StageResult(
      queue.copyWith(
        pendingSymbols: [...rest, ...requeue],
        remaining: nextRemaining,
        symbolsChecked: queue.symbolsChecked + checked,
        symbolsFailed: queue.symbolsFailed + symbolsFailed,
        candidates: queue.candidates + found.length,
      ),
      requests,
      attemptedNow.toList(),
      okRequests: okRequests,
      failedRequests: failedRequests,
      networkDown: networkDown,
    );
  }

  /// 第二道：对候选做完整评估（量比 / prior20 / liq / 窗口 / 冷却）并推送。
  Future<_StageResult> _stageB({
    required RuleRPendingQueue queue,
    required int quota,
    required DateTime now,
    required Map<String, DateTime> cooldowns,
    required Map<String, RuleRSymbolFilter> universe,
    Set<String> attempted = const {},
  }) async {
    final eligible = queue.remaining
        .where((c) => !attempted.contains(c.symbol))
        .toList();
    final take = math.min(quota, eligible.length);
    final batch = eligible.take(take).toList();
    final batchSymbols = batch.map((c) => c.symbol).toSet();
    final rest = queue.remaining
        .where((c) => !batchSymbols.contains(c.symbol))
        .toList();

    var evaluated = queue.evaluated;
    var triggered = queue.triggered;
    var pushed = queue.pushed;
    var failed = queue.failed;
    var requests = 0;
    var okRequests = 0;
    var failedRequests = 0;

    for (var i = 0; i < batch.length; i += batchSize) {
      final chunk = batch.skip(i).take(batchSize).toList();
      final results = await Future.wait(chunk.map((c) async {
        try {
          final bars = await dataSource.fetch4hKlines(
            c.symbol,
            limit: stageBKlinesLimit,
          );
          final decision = _detector.evaluate(
            symbol: c.symbol,
            bars: bars,
            nowUtc: now,
            lastAlertUtc: cooldowns[c.symbol],
          );
          return (candidate: c, decision: decision, error: null);
        } catch (err) {
          debugPrint('[RuleR] ${c.symbol} 完整评估取数失败'
              '（第 ${c.attempts + 1}/$maxAttempts 次）: $err');
          return (candidate: c, decision: null, error: err);
        }
      }));

      for (final r in results) {
        requests++;
        if (r.error != null || r.decision == null) {
          failedRequests++;
          final nextAttempt = r.candidate.withAttempt();
          if (nextAttempt.attempts < maxAttempts) {
            rest.add(nextAttempt);
            debugPrint('[RuleR] ${r.candidate.symbol} 重新入队'
                '（已尝试 ${nextAttempt.attempts}/$maxAttempts）');
          } else {
            failed++;
            debugPrint('[RuleR] ${r.candidate.symbol} 连续 $maxAttempts 次失败，'
                '计入 failed（这个合约本根没有结论）');
          }
          continue;
        }

        final decision = r.decision!;
        okRequests++;
        evaluated++;
        if (!decision.triggered) {
          if (kDebugMode && decision.rejectReason != null) {
            debugPrint('[RuleR] ${decision.symbol} 未触发：${decision.rejectReason}');
          }
          continue;
        }
        triggered++;

        final observation = RuleRObservation.fromDecision(
          decision,
          pushedAt: now,
          tickSize: universe[decision.symbol]?.tickSizeValue ?? 0,
        );
        try {
          await notifier.push(observation);
          pushed++;
          cooldowns[decision.symbol] = now; // 同根后续 tick 不再重复推
          await store.appendPaperRecord(observation);
          await store.writeCooldown(
            decision.symbol,
            now,
            cooldown: params.cooldown,
          );
          debugPrint('[RuleR] ✅ ${decision.symbol} 观察提醒已推送 '
              '(move=${(decision.move! * 100).toStringAsFixed(2)}%, '
              'vr=${decision.volRatio!.toStringAsFixed(2)}, '
              'prior20=${(decision.prior20! * 100).toStringAsFixed(2)}%, '
              'liq=${(decision.liqUsdt! / 1e8).toStringAsFixed(2)}亿)');
        } catch (err) {
          debugPrint('[RuleR] ${decision.symbol} 通知推送失败: $err');
        }
      }

      if (i + batchSize < batch.length && batchDelay > Duration.zero) {
        await Future<void>.delayed(batchDelay);
      }
    }

    return _StageResult(
      queue.copyWith(
        remaining: rest,
        evaluated: evaluated,
        triggered: triggered,
        pushed: pushed,
        failed: failed,
      ),
      requests,
      batch.map((c) => c.symbol).toList(),
      okRequests: okRequests,
      failedRequests: failedRequests,
    );
  }

  /// 收工：清队列、推进「上次已扫 bar」、打汇总日志。
  Future<RuleRScanOutcome> _finish({
    required RuleRPendingQueue queue,
    required String phase,
    required String notes,
    required int universeCount,
    required int requestsThisTick,
    int requestsOk = 0,
    int requestsFailed = 0,
    bool networkDown = false,
  }) async {
    await store.clearPendingQueue();
    await store.writeLastScannedBar(queue.barOpenTimeUtc);

    final outcome = RuleRScanOutcome(
      barOpenTimeUtc: queue.barOpenTimeUtc,
      phase: phase,
      stage: 'done',
      symbolsTotal: queue.totalSymbols,
      symbolsChecked: queue.symbolsChecked,
      symbolsFailed: queue.symbolsFailed,
      candidates: queue.candidates,
      evaluated: queue.evaluated,
      triggered: queue.triggered,
      pushed: queue.pushed,
      queued: 0,
      pendingRemaining: 0,
      failed: queue.failed,
      requests: requestsThisTick,
      requestsOk: requestsOk,
      requestsFailed: requestsFailed,
      networkDown: networkDown,
      snapshotAgeSeconds: queue.snapshotAgeSeconds,
      snapshotIsBoundary: queue.snapshotIsBoundary,
      completed: true,
    );
    debugPrint('[RuleR] 扫描完成 $outcome（宇宙 $universeCount，$notes）');
    return outcome;
  }
}
