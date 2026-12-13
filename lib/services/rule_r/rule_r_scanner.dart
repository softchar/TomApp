import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_detector.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

/// 单次扫描的结果（含请求数，便于在日志/PR 里核对请求预算）。
class RuleRScanOutcome {
  /// 本次扫描针对的 4h 根开盘时间（UTC）；跳过时为 null。
  final DateTime? barOpenTimeUtc;

  /// 粗筛后的候选数。
  final int candidates;

  /// 实际拉到 klines 并判定过的候选数。
  final int evaluated;

  /// 判定触发（规则 R 全部条件通过）的数量。
  final int triggered;

  /// 真正推送成功的数量。
  final int pushed;

  /// 因请求预算上限被丢弃的候选数（正常情况下应为 0）。
  final int skippedByBudget;

  /// 单个候选请求/判定失败数。
  final int failures;

  /// 本次扫描发起的 HTTP 请求数。
  final int requests;

  /// 粗筛是否退化成「24h 低点」宽松集（快照缺失时的冷启动补扫）。
  final bool usedFallbackPrefilter;

  /// 是否已完整完成（决定是否推进「上次已扫 bar」）。
  final bool completed;

  /// 未完成/跳过原因。
  final String? skipReason;

  const RuleRScanOutcome({
    this.barOpenTimeUtc,
    this.candidates = 0,
    this.evaluated = 0,
    this.triggered = 0,
    this.pushed = 0,
    this.skippedByBudget = 0,
    this.failures = 0,
    this.requests = 0,
    this.usedFallbackPrefilter = false,
    this.completed = false,
    this.skipReason,
  });

  @override
  String toString() =>
      'RuleRScanOutcome(bar=$barOpenTimeUtc, candidates=$candidates, '
      'evaluated=$evaluated, triggered=$triggered, pushed=$pushed, '
      'skippedByBudget=$skippedByBudget, failures=$failures, '
      'requests=$requests, fallback=$usedFallbackPrefilter, '
      'completed=$completed, skip=$skipReason)';
}

/// 规则 R 扫描器。
///
/// ## 请求预算（一次扫描 < 20 个 HTTP 请求）
/// 1. `GET /fapi/v1/exchangeInfo` —— **每天最多 1 次**（本地缓存 24h），
///    拿宇宙（USDT 本位 + PERPETUAL + TRADING）与 tickSize。
/// 2. `GET /fapi/v1/ticker/24hr` —— **固定 1 次**，全市场快照。
/// 3. `GET /fapi/v1/klines?interval=4h&limit=182` —— **逐候选 1 次**，
///    一次请求同时提供 move / vr / prior20（K 线本身）与 liq
///    （K 线自带的 quoteAssetVolume 汇总 30 天，不需要再打 /klines?interval=1d）。
///
/// 候选上限 [maxKlineRequests]（默认 17）→ 总请求 ≤ 1 + 1 + 17 = 19 < 20。
///
/// ## 粗筛（可证明是超集）
/// 触发条件要求 `lastPrice ≥ 1.08 × 上一根 4h 收盘`，而「上一根 4h 收盘」
/// 一定落在最近 24h 内，所以 `上一根收盘 ≥ 24h 低点`，于是
/// `lastPrice ≥ 1.08 × 24hLow` 是**必要条件**。
///
/// 首选更紧的等价粗筛：上一次扫描时（上一根 4h 收盘后 ~90s）落盘的
/// `lastPrice` 快照就是「上一根 4h 收盘」的近似值，于是
/// `lastPrice_now / snapshot_prev - 1 ≥ 6%` 是「4h 涨幅 ≥ 8%」的安全超集
/// （快照有 ≤2% 的漂移余量：8% / 1.02 ≈ 5.9%）。
/// 快照缺失（冷启动补扫）时，退化为 `lastPrice ≥ 1.06 × 24hLow`
/// 且 `24hHigh/24hLow ≥ 1.08` 的宽松必要条件——不会漏，但候选会变多。
class RuleRScanner {
  final RuleRDataSource dataSource;
  final RuleRStore store;
  final RuleRNotifier notifier;
  final RuleRParams params;
  final RuleRDetector _detector;

  /// 单次扫描允许的最大 klines 请求数（配合 ticker/exchangeInfo 保证 < 20）。
  final int maxKlineRequests;

  /// 候选 klines 的并发数与批间间隔（对 fapi 温柔一点）。
  final int batchSize;
  final Duration batchDelay;

  /// 粗筛阈值（百分比）。默认 6%，见类注释的超集论证。
  final double prefilterMovePct;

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

  /// 执行一次扫描（针对 [nowUtc] 时刻最近一根已收盘的 4h 根）。
  Future<RuleRScanOutcome> scanOnce({required DateTime nowUtc}) async {
    final now = nowUtc.toUtc();
    final barOpen = RuleRTime.lastClosedBarOpen(now);

    // ── 0. 同一根只扫一次 ─────────────────────────────────
    final lastScanned = await store.readLastScannedBar();
    if (lastScanned != null && !lastScanned.isBefore(barOpen)) {
      return const RuleRScanOutcome(skipReason: '该 4h 根已扫描过');
    }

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
      // 没有宇宙就无法保证只扫 USDT 永续；下次 tick 重试（不推进已扫 bar）
      return const RuleRScanOutcome(skipReason: '宇宙（exchangeInfo）不可用');
    }
    final universe = info.filters;

    // ── 2. 全市场 24h ticker（固定 1 次）──────────────────
    final prevSnapshot = await store.readSnapshot();
    List<RuleRTicker> tickers;
    try {
      tickers = await dataSource.fetchTickers24h();
      requests++;
    } catch (e) {
      debugPrint('[RuleR] ticker/24hr 获取失败: $e');
      return const RuleRScanOutcome(skipReason: 'ticker/24hr 不可用');
    }

    // 用本次 ticker 落盘快照，供**下一根**扫描做粗筛基准
    // （只落宇宙内的合约，控制 shared_preferences 体积）。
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
    final cooledDown = <String>{};
    final alive = <MapEntry<String, double>>[];
    for (final e in candidates.entries) {
      final lastAlert = cooldowns[e.key];
      if (lastAlert != null && now.difference(lastAlert) < params.cooldown) {
        cooledDown.add(e.key);
        continue;
      }
      alive.add(e);
    }

    // ── 5. 预算排序：估算涨幅大的先扫 ──────────────────────
    alive.sort((a, b) => b.value.compareTo(a.value));
    final skippedByBudget =
        alive.length > maxKlineRequests ? alive.length - maxKlineRequests : 0;
    final toScan = alive.take(maxKlineRequests).toList();

    if (skippedByBudget > 0) {
      debugPrint('[RuleR] ⚠ 候选数 ${alive.length} 超过本根预算 $maxKlineRequests，'
          '丢弃 $skippedByBudget 个（估算涨幅最小的一批）');
    }

    // ── 6. 逐候选精算 ─────────────────────────────────────
    var evaluated = 0;
    var triggered = 0;
    var pushed = 0;
    var failures = 0;

    for (var i = 0; i < toScan.length; i += batchSize) {
      final batch = toScan.skip(i).take(batchSize).toList();
      final results = await Future.wait(batch.map((e) async {
        try {
          final bars = await dataSource.fetch4hKlines(e.key);
          requests++;
          final decision = _detector.evaluate(
            symbol: e.key,
            bars: bars,
            nowUtc: now,
            lastAlertUtc: cooldowns[e.key],
          );
          return decision;
        } catch (err) {
          debugPrint('[RuleR] ${e.key} klines/判定失败: $err');
          return null;
        }
      }));

      for (final decision in results) {
        if (decision == null) {
          failures++;
          continue;
        }
        evaluated++;
        if (!decision.triggered) {
          if (kDebugMode && decision.rejectReason != null) {
            debugPrint('[RuleR] ${decision.symbol} 未触发：${decision.rejectReason}');
          }
          continue;
        }
        triggered++;

        final tickSize = universe[decision.symbol]?.tickSizeValue ?? 0;
        final observation = RuleRObservation.fromDecision(
          decision,
          pushedAt: now,
          tickSize: tickSize,
        );

        try {
          await notifier.push(observation);
          pushed++;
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

      if (i + batchSize < toScan.length && batchDelay > Duration.zero) {
        await Future<void>.delayed(batchDelay);
      }
    }

    // ── 7. 推进「上次已扫 bar」────────────────────────────
    // 有候选但全部失败（网络断了）：不推进，等下一次 tick 重试。
    final completed = toScan.isEmpty || evaluated > 0;
    if (completed) {
      await store.writeLastScannedBar(barOpen);
    }

    final outcome = RuleRScanOutcome(
      barOpenTimeUtc: barOpen,
      candidates: candidates.length,
      evaluated: evaluated,
      triggered: triggered,
      pushed: pushed,
      skippedByBudget: skippedByBudget,
      failures: failures,
      requests: requests,
      usedFallbackPrefilter: usedFallback,
      completed: completed,
      skipReason: completed ? null : '候选请求全部失败，等待重试',
    );

    debugPrint('[RuleR] 扫描完成 $outcome '
        '（宇宙 ${universe.length}，冷却中 ${cooledDown.length}）');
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
