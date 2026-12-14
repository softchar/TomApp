import 'package:flutter/foundation.dart';

import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

/// 网络健康判定与通知去抖。
///
/// 为什么需要：代理关掉 / 飞行模式时，扫描会一直静默失败 —— 用户看到的「没有异动」
/// 其实是「根本没跑」。所以连续 [failureThreshold] 次**完整扫描全失败**就明确说一句
/// 「暂停：网络未就绪」，恢复时再说一句「已恢复」并带上第一根被补扫的 bar 时间。
///
/// 去抖：只在「跨过阈值的那一次」和「恢复的那一次」各弹一条，
/// 之后继续失败只记账不打脸（否则 5s 一个 tick 会刷屏）。
///
/// 通知用回调注入（不直接依赖通知插件）：单测可以只数回调次数，
/// 后台 isolate 没初始化通知时也能照常记账。
class RuleRNetworkHealth {
  /// 连续几次完整扫描全失败才提示。
  ///
  /// 2 次：一次可能是瞬时抖动（切基站 / 代理重连），两次就大概率是真断了。
  static const int failureThreshold = 2;

  final RuleRStore store;

  /// 弹「暂停」通知。
  final Future<void> Function(int consecutiveFailures)? onPaused;

  /// 弹「恢复」通知（带恢复后第一根被补扫的 bar）。
  final Future<void> Function(DateTime? barOpenTimeUtc)? onResumed;

  RuleRNetworkHealth({
    required this.store,
    this.onPaused,
    this.onResumed,
  });

  /// 记录一次扫描结果，返回本次触发的动作（单测据此断言去抖行为）。
  ///
  /// - [RuleRNetworkAction.paused]：本次跨过阈值，已推送「暂停」通知；
  /// - [RuleRNetworkAction.resumed]：本次从失败态恢复，已推送「恢复」通知；
  /// - [RuleRNetworkAction.none]：不需要提示。
  Future<RuleRNetworkAction> recordScan(
    RuleRScanOutcome outcome, {
    required DateTime nowUtc,
  }) async {
    // 跳过类结果（已扫过 / 剔除窗口）不代表网络状态
    if (outcome.phase == 'skip' || outcome.phase == 'skip-window') {
      return RuleRNetworkAction.none;
    }

    if (outcome.networkDown) {
      final streak = (await store.readNetworkFailStreak()) + 1;
      await store.writeNetworkFailStreak(streak);
      debugPrint('[RuleR] ⚠ network_fail 连续第 $streak 次扫描全部请求失败'
          '（成功 ${outcome.requestsOk} / 失败 ${outcome.requestsFailed}）');

      // 只在「刚跨过阈值」时弹一次；之后继续失败只记账
      if (streak == failureThreshold) {
        await store.appendNetworkEvent(RuleRNetworkEvent(
          type: RuleRNetworkEvent.typeFail,
          atUtc: nowUtc.toUtc(),
          consecutiveFailures: streak,
          detail: '成功 ${outcome.requestsOk} / 失败 ${outcome.requestsFailed}',
        ));
        try {
          await onPaused?.call(streak);
        } catch (e) {
          debugPrint('[RuleR] 推送「暂停」通知失败: $e');
        }
        return RuleRNetworkAction.paused;
      }
      return RuleRNetworkAction.none;
    }

    // 有成功请求 → 网络是通的
    if (outcome.requestsOk > 0) {
      final streak = await store.readNetworkFailStreak();
      if (streak >= failureThreshold) {
        debugPrint('[RuleR] ✅ network_ok 网络恢复（此前连续失败 $streak 次），'
            '补扫 bar=${outcome.barOpenTimeUtc?.toIso8601String() ?? '未知'}');
        await store.appendNetworkEvent(RuleRNetworkEvent(
          type: RuleRNetworkEvent.typeOk,
          atUtc: nowUtc.toUtc(),
          consecutiveFailures: streak,
          barOpenTimeUtc: outcome.barOpenTimeUtc,
        ));
        await store.writeNetworkFailStreak(0);
        try {
          await onResumed?.call(outcome.barOpenTimeUtc);
        } catch (e) {
          debugPrint('[RuleR] 推送「恢复」通知失败: $e');
        }
        return RuleRNetworkAction.resumed;
      }
      if (streak != 0) await store.writeNetworkFailStreak(0);
    }

    return RuleRNetworkAction.none;
  }
}

/// [RuleRNetworkHealth.recordScan] 触发的动作。
enum RuleRNetworkAction { none, paused, resumed }
