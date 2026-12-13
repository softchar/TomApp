import 'package:flutter/foundation.dart';

import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

/// 规则 R 的调度器：把「是否该扫」与「真的去扫」粘起来。
///
/// 调度口径：
/// - 每根 4h 根（UTC 00/04/08/12/16/20）**收盘后 [postCloseDelay]（默认 90s）
///   到 120s 之间**扫一次——由调用方以「秒级 tick + 纯内存判断」的方式驱动，
///   判断依据是**上次扫过的 4h 根时间戳**，而不是累加计时器。
/// - 进程/手机重启后：最近一根已收盘的 4h 根若没扫过，下一次 tick 就补扫一次。
/// - 同一根只扫一次（扫成功才推进 lastScannedBar）。
///
/// 这样避免历史上秒级 `Timer.periodic` 直接触发网络+notifyListeners 造成的
/// 通知洪水 / ANR（MIUI 会直接杀进程）。
class RuleRRunner {
  final RuleRStore store;
  final RuleRScanner scanner;

  /// 收盘后延迟多久再扫（60–120s 区间内）。
  final Duration postCloseDelay;

  bool _busy = false;

  /// 内存缓存的「上次已扫 4h 根」，避免每 5s 都去读一次 shared_preferences。
  DateTime? _lastScannedBar;
  bool _lastScannedLoaded = false;

  RuleRRunner({
    required this.store,
    required this.scanner,
    this.postCloseDelay = const Duration(seconds: 90),
  });

  /// 是否到了该扫的时刻（纯内存判断，不发请求，可每 5s 调一次）。
  ///
  /// [lastScannedBar] 为已扫过的 4h 根开盘时间（UTC）。
  static bool isDue({
    required DateTime nowUtc,
    required DateTime? lastScannedBar,
    Duration postCloseDelay = const Duration(seconds: 90),
  }) {
    final bar = RuleRTime.lastClosedBarOpen(nowUtc);
    // 这根已经扫过
    if (lastScannedBar != null && !lastScannedBar.isBefore(bar)) return false;
    // 还没到「收盘 + 延迟」
    final earliest = bar.add(RuleRTime.barDuration).add(postCloseDelay);
    return !nowUtc.isBefore(earliest);
  }

  /// 每次 tick 调一次：到了该扫的时刻才真的发请求。
  ///
  /// 返回 null 表示本次没有扫描（不到时间/已扫过/上一次还在跑）。
  Future<RuleRScanOutcome?> tick(DateTime nowUtc) async {
    if (_busy) return null;

    final now = nowUtc.toUtc();
    if (!_lastScannedLoaded) {
      _lastScannedBar = await store.readLastScannedBar();
      _lastScannedLoaded = true;
    }
    if (!isDue(
      nowUtc: now,
      lastScannedBar: _lastScannedBar,
      postCloseDelay: postCloseDelay,
    )) {
      return null;
    }

    _busy = true;
    try {
      final bar = RuleRTime.lastClosedBarOpen(now);
      final isCatchUp = _lastScannedBar == null ||
          _lastScannedBar!.isBefore(bar.subtract(RuleRTime.barDuration));
      debugPrint('[RuleR] 开始扫描 bar=${bar.toIso8601String()}'
          '${isCatchUp ? '（补扫）' : ''}');
      final outcome = await scanner.scanOnce(nowUtc: now);
      if (outcome.completed && outcome.barOpenTimeUtc != null) {
        _lastScannedBar = outcome.barOpenTimeUtc;
      }
      return outcome;
    } catch (e, st) {
      debugPrint('[RuleR] 扫描异常: $e\n$st');
      return null;
    } finally {
      _busy = false;
    }
  }
}
