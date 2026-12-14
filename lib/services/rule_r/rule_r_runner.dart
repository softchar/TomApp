import 'package:flutter/foundation.dart';

import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_network_health.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

/// 规则 R 的调度器：把「是否该扫」与「真的去扫」粘起来。
///
/// 调度口径（两条腿，互不依赖）：
/// 1. **系统精确闹钟**（`RuleRAlarmReceiver`）：4h 收盘后 90s 由 AlarmManager 唤醒，
///    进程已被系统收走时也能拉起服务跑一次扫描 —— 这是主路径。
/// 2. **App 内 5s tick**：进程活着时顺手兜一层；与闹钟重复触发不会双份扫描
///    （`lastScannedBar` + 待评队列保证幂等）。
///
/// 判断依据始终是**上次扫过的 4h 根时间戳**，而不是累加计时器 / 秒级定时器
/// （历史上秒级 `Timer.periodic` 直接发请求导致过通知洪水 + ANR，MIUI 会杀进程）。
class RuleRRunner {
  final RuleRStore store;
  final RuleRScanner scanner;

  /// 网络健康（失败计数 + 暂停/恢复通知）；null = 不统计。
  final RuleRNetworkHealth? health;

  /// 收盘后延迟多久再扫（60–120s 区间内）。
  final Duration postCloseDelay;

  /// 判定「网络不可用」且已提示过之后，多久内不再重试（省电 + 省请求）。
  ///
  /// 必须在**提示之后**才退避：先让连续 2 次失败尽快发生（~10 秒内），
  /// 用户才会及时看到「暂停」通知；之后再按 10 分钟退避。
  final Duration networkBackoff;

  bool _busy = false;

  /// 内存缓存的「上次已扫 4h 根」，避免每 5s 都去读一次 shared_preferences。
  DateTime? _lastScannedBar;
  bool _lastScannedLoaded = false;

  /// 网络不可用时的退避截止时刻。
  DateTime? _backoffUntil;

  RuleRRunner({
    required this.store,
    required this.scanner,
    this.health,
    this.postCloseDelay = const Duration(seconds: 90),
    this.networkBackoff = const Duration(minutes: 10),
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
  /// 返回 null 表示本次没有扫描（不到时间 / 已扫过 / 上一次还在跑 / 网络退避中）。
  Future<RuleRScanOutcome?> tick(DateTime nowUtc) async {
    if (_busy) return null;

    final now = nowUtc.toUtc();

    // 网络不可用后的退避窗口内直接返回（省电；闹钟会按 10 分钟重试）
    final backoff = _backoffUntil;
    if (backoff != null) {
      if (now.isBefore(backoff)) return null;
      _backoffUntil = null;
    }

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
      // 「开始 / 继续 / 跳过」的分阶段日志由 scanner 自己打（它知道本 tick 到底在
      // 第一道还是第二道、是不是补扫），这里不再重复打一行容易误导的「开始扫描」。
      final outcome = await scanner.scanOnce(nowUtc: now);
      if (outcome.completed && outcome.barOpenTimeUtc != null) {
        _lastScannedBar = outcome.barOpenTimeUtc;
      }

      // 网络健康：连续全失败 → 提示一次；恢复 → 提示一次（去抖在 health 里）
      if (health != null) {
        final action = await health!.recordScan(outcome, nowUtc: now);
        if (action == RuleRNetworkAction.resumed) {
          _backoffUntil = null;
        }
      }
      if (outcome.networkDown) {
        final streak = await store.readNetworkFailStreak();
        if (streak >= RuleRNetworkHealth.failureThreshold) {
          _backoffUntil = now.add(networkBackoff);
          debugPrint('[RuleR] 网络不可用（连续 $streak 次）→ '
              '退避 ${networkBackoff.inMinutes} 分钟再试');
        }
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
