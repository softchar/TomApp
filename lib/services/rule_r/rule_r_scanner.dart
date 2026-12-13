import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_detector.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

/// 单次扫描（一个 tick）的结果。
///
/// 字段语义：`candidates/evaluated/triggered/pushed/failed` 是**本根 4h 的累计**，
/// `requests` 是**本次 tick** 花掉的 HTTP 请求数，`pendingRemaining` 是本次结束后
/// 还没评的候选数（>0 表示下一个 tick 会继续，不会丢）。
class RuleRScanOutcome {
  /// 本次扫描针对的 4h 根开盘时间（UTC）；跳过时为 null。
  final DateTime? barOpenTimeUtc;

  /// 本次动作：`start` / `continue` / `skip`。
  final String phase;

  /// 本根入队（已剔除 24h 冷却）的候选总数，累计。
  final int candidates;

  /// 本根已评估数（累计）。
  final int evaluated;

  /// 本根判定触发数（累计）。
  final int triggered;

  /// 本根推送成功数（累计）。
  final int pushed;

  /// 本次新入队（留给后续 tick）的候选数。
  final int queued;

  /// 本次结束后队列里还剩多少候选（0 = 本根评完）。
  final int pendingRemaining;

  /// 本根评估失败（重试到上限仍失败）的候选数（累计）。
  final int failed;

  /// 本次 tick 发起的 HTTP 请求数。
  final int requests;

  /// 粗筛是否退化成「24h 低点」宽松集（快照缺失时的冷启动补扫）。
  final bool usedFallbackPrefilter;

  /// 本根是否已全部评估完（决定是否推进「上次已扫 bar」）。
  final bool completed;

  /// 未完成/跳过原因。
  final String? skipReason;

  const RuleRScanOutcome({
    this.barOpenTimeUtc,
    this.phase = 'start',
    this.candidates = 0,
    this.evaluated = 0,
    this.triggered = 0,
    this.pushed = 0,
    this.queued = 0,
    this.pendingRemaining = 0,
    this.failed = 0,
    this.requests = 0,
    this.usedFallbackPrefilter = false,
    this.completed = false,
    this.skipReason,
  });

  @override
  String toString() =>
      'RuleRScanOutcome(phase=$phase, bar=$barOpenTimeUtc, '
      'candidates=$candidates, evaluated=$evaluated, triggered=$triggered, '
      'pushed=$pushed, queued=$queued, pendingRemaining=$pendingRemaining, '
      'failed=$failed, requests=$requests, fallback=$usedFallbackPrefilter, '
      'completed=$completed, skip=$skipReason)';
}

/// 规则 R 扫描器。
///
/// ## 不漏候选：持久化待评队列
/// 粗筛只是「必要条件超集」（冷启动时走宽松路径会给出几十个候选）。若按每 tick 的
/// 请求预算直接截断，排在预算之外的真正 +8% 事件会被**静默漏掉**。所以本实现把
/// 本根没评完的候选写进 `rule_r_pending_queue_v1`，后续 tick 继续评，直到队列
/// 清空才推进「上次已扫 bar」；跨到新根时放弃旧队列并打日志（不会静默）。
///
/// ## 请求预算（每个 tick 仍 < 20 个 HTTP 请求）
/// 1. `GET /fapi/v1/exchangeInfo` —— **每天最多 1 次**（本地缓存 24h），weight=1。
/// 2. `GET /fapi/v1/ticker/24hr` —— **每根 bar 1 次**（开始扫时），weight=40。
/// 3. `GET /fapi/v1/klines?interval=4h&limit=182` —— 每个候选 1 次，**weight=2**
///    （fapi klines 权重档：limit<100 → 1，100–499 → 2，500–999 → 5，≥1000 → 10）。
///
/// 每个 tick 最多 [maxKlineRequests]（默认 17）个候选 → 单 tick 请求数 ≤ 18
/// （冷缓存 exchangeInfo 时 19），weight ≤ 40 + 17×2 + 1 = 75，
/// 对比 fapi 的 2400 weight/min/IP 只用 3.1%。队列长度不设上限：
/// 60~100 个候选会在 4~6 个 tick（20~30 秒）内评完，仍在同一根 4h 内。
///
/// ## 粗筛（可证明是超集）
/// 触发条件要求 `lastPrice ≥ 1.08 × 上一根 4h 收盘`。
/// - 首选：上次扫描（上一根收盘后 ~90s）落盘的 `lastPrice` 快照就是「上一根收盘」的
///   近似值，`lastPrice_now / snapshot_prev − 1 ≥ 6%` 是「4h ≥ 8%」的安全超集
///   （90s 漂移 δ ≤ 2% 时下界 1.08/(1+δ) ≈ 1.059）。
/// - 退化（快照缺失）：`lastPrice ≥ 1.06 × 24hLow` 且 `24hHigh/24hLow ≥ 1.08`，
///   两条都是必要条件，所以不漏，但候选会变多 —— 于是需要上面的待评队列。
class RuleRScanner {
  final RuleRDataSource dataSource;
  final RuleRStore store;
  final RuleRNotifier notifier;
  final RuleRParams params;
  final RuleRDetector _detector;

  /// 每个 tick 允许的最大 klines 请求数（配合 ticker/exchangeInfo 保证 < 20）。
  final int maxKlineRequests;

  /// 候选 klines 的并发数与批间间隔（对 fapi 温柔一点）。
  final int batchSize;
  final Duration batchDelay;

  /// 粗筛阈值（百分比）。默认 6%，见类注释的超集论证。
  final double prefilterMovePct;

  /// 单个候选最多尝试评估次数（失败会重新排队）。
  static const int maxAttempts = 3;

  RuleRScanner({
    required this.dataSource,
    required this.store,
    required this.notifier,
    this.params = const RuleRParams(),
    this.maxKlineRequests = 17,
    this.batchSize = 4,
    this.batchDelay = const Duration(milliseconds: 150),
    this.prefilterMovePct = 6.0,
    RuleRDetector? detector,
  }) : _detector = detector ?? RuleRDetector(params: params);

  /// 执行一次扫描动作：开始扫一根新 bar，或继续上一 tick 没评完的队列。
  Future<RuleRScanOutcome> scanOnce({required DateTime nowUtc}) async {
    final now = nowUtc.toUtc();
    final barOpen = RuleRTime.lastClosedBarOpen(now);

    // ── A. 有待评队列？同一根继续，跨根放弃（并打日志）──────
    final pending = await store.readPendingQueue();
    if (pending != null) {
      if (pending.barOpenTimeUtc.isAtSameMomentAs(barOpen)) {
        debugPrint('[RuleR] 继续扫描 bar=${barOpen.toIso8601String()} '
            '剩余 ${pending.remaining.length} 个候选'
            '（本根已评 ${pending.evaluated}/${pending.totalCandidates}）');
        return _drain(now: now, queue: pending, phase: 'continue');
      }
      debugPrint('[RuleR] ⚠ 放弃上一根的待评队列 '
          '(bar=${pending.barOpenTimeUtc.toIso8601String()}, '
          '剩余 ${pending.remaining.length} 个，'
          '已评 ${pending.evaluated}/${pending.totalCandidates})：'
          '已经跨到新根 ${barOpen.toIso8601String()}');
      await store.clearPendingQueue();
    }

    // ── B. 同一根已扫完 ───────────────────────────────────
    final lastScanned = await store.readLastScannedBar();
    if (lastScanned != null && !lastScanned.isBefore(barOpen)) {
      return RuleRScanOutcome(
        phase: 'skip',
        barOpenTimeUtc: barOpen,
        skipReason: '该 4h 根已扫描过',
      );
    }

    return _start(now: now, barOpen: barOpen);
  }

  /// 开始扫一根新 bar：拉 ticker → 粗筛 → 建队列 → 评第一批。
  Future<RuleRScanOutcome> _start({
    required DateTime now,
    required DateTime barOpen,
  }) async {
    var requests = 0;

    // ── 1. 宇宙 + tickSize（每天缓存一次）──────────────────
    var info = await store.readFreshExchangeInfo(now);
    if (info == null) {
      try {
        final filters = await dataSource.fetchExchangeInfo();
        requests++;
        info = RuleRExchangeInfo(savedAtUtc: now, filters: filters);
        await store.writeExchangeInfo(info);
      } catch (e) {
        debugPrint('[RuleR] exchangeInfo 获取失败: $e');
      }
    }
    if (info == null || info.filters.isEmpty) {
      return const RuleRScanOutcome(
        phase: 'skip',
        skipReason: '宇宙（exchangeInfo）不可用',
      );
    }
    final universe = info.filters;

    // ── 2. 全市场 24h ticker（每根 bar 1 次）──────────────
    final prevSnapshot = await store.readSnapshot();
    final List<RuleRTicker> tickers;
    try {
      tickers = await dataSource.fetchTickers24h();
      requests++;
    } catch (e) {
      debugPrint('[RuleR] ticker/24hr 获取失败: $e');
      return const RuleRScanOutcome(
        phase: 'skip',
        skipReason: 'ticker/24hr 不可用',
      );
    }

    // 用本次 ticker 落盘快照，供**下一根** bar 做粗筛基准
    final snapshotPrices = <String, double>{};
    final tickerBySymbol = <String, RuleRTicker>{};
    for (final t in tickers) {
      if (t.lastPrice <= 0 || !universe.containsKey(t.symbol)) continue;
      tickerBySymbol[t.symbol] = t;
      snapshotPrices[t.symbol] = t.lastPrice;
    }
    await store.writeSnapshot(
      RuleRSnapshot(barOpenTimeUtc: barOpen, prices: snapshotPrices),
    );

    // ── 3. 粗筛 ───────────────────────────────────────────
    final prevBarOpen = barOpen.subtract(RuleRTime.barDuration);
    final baseline = (prevSnapshot != null &&
            prevSnapshot.barOpenTimeUtc.isAtSameMomentAs(prevBarOpen))
        ? prevSnapshot.prices
        : null;
    final usedFallback = baseline == null;

    final candidates = <String, double>{}; // symbol → 估算 4h 涨幅
    for (final entry in tickerBySymbol.entries) {
      final symbol = entry.key;
      final last = entry.value.lastPrice;

      if (baseline != null) {
        final base = baseline[symbol];
        if (base == null || base <= 0) {
          // 快照里没有这个合约（新上市）：按宽松必要条件判断
          if (_passesLoosePrefilter(entry.value)) {
            candidates[symbol] = _estimateLoose(entry.value);
          }
          continue;
        }
        final estMove = last / base - 1;
        if (estMove * 100 >= prefilterMovePct) {
          candidates[symbol] = estMove;
        }
      } else {
        if (_passesLoosePrefilter(entry.value)) {
          candidates[symbol] = _estimateLoose(entry.value);
        }
      }
    }

    // ── 4. 24h 冷却（先过滤，省请求）───────────────────────
    final cooldowns = await store.readCooldowns();
    var cooledDown = 0;
    final alive = <RuleRPendingCandidate>[];
    for (final e in candidates.entries) {
      final lastAlert = cooldowns[e.key];
      if (lastAlert != null && now.difference(lastAlert) < params.cooldown) {
        cooledDown++;
        continue;
      }
      alive.add(RuleRPendingCandidate(symbol: e.key, estMove: e.value));
    }

    // ── 5. 排序（估算涨幅大的先评）+ 建待评队列 ────────────
    alive.sort((a, b) => b.estMove.compareTo(a.estMove));

    final queue = RuleRPendingQueue(
      barOpenTimeUtc: barOpen,
      remaining: alive,
      totalCandidates: alive.length,
      requests: requests,
      usedFallbackPrefilter: usedFallback,
    );

    if (alive.isEmpty) {
      // 本根没有候选：不需要任何 klines 请求，直接收工
      return _finish(
        queue: queue,
        phase: 'start',
        notes: '候选 0 个',
        cooledDown: cooledDown,
        universeCount: universe.length,
        requestsThisTick: requests,
      );
    }

    debugPrint('[RuleR] 粗筛 ${candidates.length} 个'
        '${usedFallback ? '（快照缺失，宽松粗筛）' : ''}，'
        '冷却剔除 $cooledDown 个，入队 ${alive.length} 个；'
        '本 tick 先评 ${alive.length <= maxKlineRequests ? alive.length : maxKlineRequests} 个，'
        '其余 ${alive.length <= maxKlineRequests ? 0 : alive.length - maxKlineRequests} 个'
        '入待评队列（后续 tick 继续，不丢）');

    return _drain(
      now: now,
      queue: queue,
      phase: 'start',
      requestsBeforeBatch: requests,
    );
  }

  /// 评估队列里的一批（最多 [maxKlineRequests] 个），决定收工还是留给下一 tick。
  Future<RuleRScanOutcome> _drain({
    required DateTime now,
    required RuleRPendingQueue queue,
    required String phase,
    int requestsBeforeBatch = 0,
  }) async {
    final batchCount = queue.remaining.length <= maxKlineRequests
        ? queue.remaining.length
        : maxKlineRequests;
    final batch = queue.remaining.take(batchCount).toList();
    final rest = queue.remaining.skip(batchCount).toList();

    var evaluated = queue.evaluated;
    var triggered = queue.triggered;
    var pushed = queue.pushed;
    var failed = queue.failed;
    var requestsThisTick = 0;

    // 同一根 bar 跨 tick 继续时也要重读冷却表：
    // 上一次 tick 可能刚推过某合约，同一根里不该再推第二次。
    final cooldowns = await store.readCooldowns();
    final universe = (await store.readExchangeInfo())?.filters ?? {};

    for (var i = 0; i < batch.length; i += batchSize) {
      final chunk = batch.skip(i).take(batchSize).toList();
      final results = await Future.wait(chunk.map((c) async {
        try {
          final bars = await dataSource.fetch4hKlines(c.symbol);
          requestsThisTick++;
          final decision = _detector.evaluate(
            symbol: c.symbol,
            bars: bars,
            nowUtc: now,
            lastAlertUtc: cooldowns[c.symbol],
          );
          return (candidate: c, decision: decision, error: null);
        } catch (err) {
          debugPrint('[RuleR] ${c.symbol} klines/判定失败'
              '（attempt ${c.attempts + 1}）: $err');
          return (candidate: c, decision: null, error: err);
        }
      }));

      for (final r in results) {
        if (r.error != null || r.decision == null) {
          final nextAttempt = r.candidate.withAttempt();
          if (nextAttempt.attempts < maxAttempts) {
            // 重新排队：网络抖动不该让候选被静默丢掉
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

    final drained = queue.copyWith(
      remaining: rest,
      evaluated: evaluated,
      triggered: triggered,
      pushed: pushed,
      failed: failed,
      requests: queue.requests + requestsThisTick,
    );

    if (drained.isEmpty) {
      return _finish(
        queue: drained,
        phase: phase,
        notes: '队列已清空',
        cooledDown: 0,
        universeCount: universe.length,
        requestsThisTick: requestsBeforeBatch + requestsThisTick,
      );
    }

    // 还没评完：落盘，等下一个 tick 继续（不丢候选）
    await store.writePendingQueue(drained);
    final outcome = RuleRScanOutcome(
      barOpenTimeUtc: drained.barOpenTimeUtc,
      phase: phase,
      candidates: drained.totalCandidates,
      evaluated: drained.evaluated,
      triggered: drained.triggered,
      pushed: drained.pushed,
      queued: drained.remaining.length,
      pendingRemaining: drained.remaining.length,
      failed: drained.failed,
      requests: requestsBeforeBatch + requestsThisTick,
      usedFallbackPrefilter: drained.usedFallbackPrefilter,
      completed: false,
    );
    debugPrint('[RuleR] 本 tick 评完一批：$outcome （下一 tick 继续）');
    return outcome;
  }

  /// 收工：清队列、推进「上次已扫 bar」、打汇总日志。
  Future<RuleRScanOutcome> _finish({
    required RuleRPendingQueue queue,
    required String phase,
    required String notes,
    required int cooledDown,
    required int universeCount,
    required int requestsThisTick,
  }) async {
    await store.clearPendingQueue();
    await store.writeLastScannedBar(queue.barOpenTimeUtc);

    final outcome = RuleRScanOutcome(
      barOpenTimeUtc: queue.barOpenTimeUtc,
      phase: phase,
      candidates: queue.totalCandidates,
      evaluated: queue.evaluated,
      triggered: queue.triggered,
      pushed: queue.pushed,
      queued: 0,
      pendingRemaining: 0,
      failed: queue.failed,
      requests: requestsThisTick,
      usedFallbackPrefilter: queue.usedFallbackPrefilter,
      completed: true,
    );
    debugPrint('[RuleR] 扫描完成 $outcome '
        '（宇宙 $universeCount，冷却中 $cooledDown，$notes）');
    return outcome;
  }

  /// 宽松必要条件：`lastPrice ≥ 1.06 × 24hLow` 且 24h 振幅 ≥ 8%。
  ///
  /// 两者都是「4h 涨幅 ≥ 8%」的必要条件（见类注释），因此不会漏事件。
  bool _passesLoosePrefilter(RuleRTicker t) {
    if (t.lowPrice <= 0 || t.highPrice <= 0) return false;
    if (t.lastPrice < 1.06 * t.lowPrice) return false;
    if (t.highPrice / t.lowPrice < 1.08) return false;
    return true;
  }

  double _estimateLoose(RuleRTicker t) {
    return t.lowPrice <= 0 ? 0 : t.lastPrice / t.lowPrice - 1;
  }
}
