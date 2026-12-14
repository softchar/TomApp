import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'package:tomapp/services/rule_r/rule_r_alarm.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

/// 一次「闹钟把 App 叫醒」的记录。
class RuleRAlarmWake {
  /// 原生写入唤醒标记的时刻（UTC）。
  final DateTime atUtc;

  /// `boundary`（4h 边界）/ `retry`（10 分钟重试）/ `test`（debug 测试闹钟）。
  final String kind;

  /// 距唤醒过了多久（服务启动耗时）。
  final Duration age;

  const RuleRAlarmWake({
    required this.atUtc,
    required this.kind,
    required this.age,
  });

  bool get isBoundary => kind == 'boundary';
}

/// 处理「这次进程启动是闹钟叫醒的吗」。
///
/// 原生 `RuleRAlarmReceiver` 在拉起服务前往 SharedPreferences 写
/// `rule_r_alarm_wake_at` / `rule_r_alarm_wake_kind`（带 `flutter.` 前缀，
/// Dart 侧读到的就是同名 key）。这里读一次、清掉，避免下一次普通启动误判。
class RuleRBackgroundWake {
  const RuleRBackgroundWake._();

  /// 唤醒标记的有效窗口：超过这个时间说明是陈旧标记（例如服务被杀后残留），忽略。
  static const Duration freshWindow = Duration(minutes: 5);

  /// 取出并清除唤醒标记；不是闹钟唤醒时返回 null。
  static Future<RuleRAlarmWake?> take(RuleRStore store) async {
    final at = await store.readAlarmWakeAt();
    if (at == null) return null;
    final kind = await store.readAlarmWakeKind() ?? 'boundary';
    await store.clearAlarmWake();

    final age = DateTime.now().toUtc().difference(at);
    if (age.isNegative || age > freshWindow) {
      debugPrint('[RuleR] 忽略陈旧闹钟标记（$kind，距唤醒 ${age.inSeconds}s）');
      return null;
    }
    return RuleRAlarmWake(atUtc: at, kind: kind, age: age);
  }
}

/// 排闹钟的统一入口（UI isolate 用）。
class RuleRAlarmBootstrap {
  const RuleRAlarmBootstrap._();

  /// 启动时排一次（原生会自己判断：待评未清空 → 10 分钟重试，否则下一根边界）。
  ///
  /// 闹钟链条本身由原生接收器自我延续；这里只是「装 App 后第一次」的起点，
  /// 以及顺手把权限状态带回来给界面提示。
  static Future<RuleRAlarmStatus> ensureScheduled() async {
    final status = await RuleRAlarmChannel.scheduleNext();
    if (status.error != null) {
      debugPrint('[RuleR] 排 4h 边界闹钟失败: ${status.error}');
    } else {
      debugPrint('[RuleR] 4h 边界闹钟已排: at=${status.triggerAtUtc} '
          'kind=${status.kind} exact=${status.exact} '
          'canExact=${status.canExact}');
    }
    return status;
  }

  /// 生成本地化提示（`canExact == false` 时说明会延迟）。
  static String? permissionHint(RuleRAlarmStatus status) {
    if (status.error != null) return null;
    if (status.canExact) return null;
    return '规则 R 闹钟未获得「精确闹钟」权限，扫描可能延迟几分钟（不会漏，只是晚一点）';
  }
}

/// 把「App 是否在前台」写进本地存储。
///
/// 闹钟驱动的扫描结束后据此决定要不要退掉后台服务：UI 在前台时服务本来也该活着
/// （快速上涨提醒要用），UI 不在前台就「扫完即退」，不常驻。
class RuleRUiPresence with WidgetsBindingObserver {
  final RuleRStore store;

  RuleRUiPresence({RuleRStore? store}) : store = store ?? RuleRStore();

  void start() {
    WidgetsBinding.instance.addObserver(this);
    // 冷启动时先按前台处理（resumed 事件在首帧后才会到）
    unawaited(store.setUiForeground(true));
  }

  void stop() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(store.setUiForeground(false));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    unawaited(store.setUiForeground(foreground));
    if (kDebugMode) {
      debugPrint('[RuleR] UI 生命周期: $state → foreground=$foreground');
    }
  }
}
