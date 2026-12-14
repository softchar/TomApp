import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:tomapp/models/rule_r_observation.dart';

/// 规则 R 闹钟的时间计算（纯函数，便于单测）。
///
/// 闹钟口径：每根 4h 根（UTC 00/04/08/12/16/20）**收盘后 [postCloseDelay]（90s）**
/// 唤醒一次；同一根 bar 没评完（待评队列非空）时改为 10 分钟后再试一次。
class RuleRAlarmPlan {
  const RuleRAlarmPlan._();

  /// 收盘后多久唤醒（与 `RuleRRunner.postCloseDelay` / Kotlin `POST_CLOSE_DELAY_MS` 一致）。
  static const Duration postCloseDelay = Duration(seconds: 90);

  /// 待评队列没清空时的重试间隔。
  static const Duration retryInterval = Duration(minutes: 10);

  /// 下一根 4h 边界收盘 + 90s（严格晚于 [nowUtc]）。
  ///
  /// 唤醒时刻永远是 `h:01:30 UTC`（h ∈ {0,4,8,12,16,20}）。注意 h 是**收盘**小时：
  /// 12:00 收盘的唤醒是 12:01:30，20:00 收盘的唤醒是次日 00:01:30。
  ///
  /// 例：now = 16:01:00Z（16:00 那根刚收盘 60s）→ 16:01:30Z（不跳根）；
  /// now = 16:01:30Z → 20:01:30Z；now = 23:59:00Z → 次日 00:01:30Z。
  static DateTime nextBoundaryWake(DateTime nowUtc) {
    final now = nowUtc.toUtc();
    var wake = RuleRTime.floorToBoundary(now).add(postCloseDelay);
    while (!wake.isAfter(now)) {
      wake = wake.add(RuleRTime.barDuration);
    }
    return wake;
  }

  /// 待评没清空时的重试时刻。
  static DateTime retryWake(DateTime nowUtc) =>
      nowUtc.toUtc().add(retryInterval);

  /// 该排哪一种：pending 未清空 → 10 分钟重试；否则下一根边界 + 90s。
  static DateTime nextWake({
    required DateTime nowUtc,
    required bool pending,
  }) =>
      pending ? retryWake(nowUtc) : nextBoundaryWake(nowUtc);
}

/// 原生闹钟排期结果。
class RuleRAlarmStatus {
  /// 是否成功排上。
  final bool scheduled;

  /// 这一闹是否是「精确闹钟」（`setExactAndAllowWhileIdle`）。
  final bool exact;

  /// 系统是否允许精确闹钟（Android 12+ `canScheduleExactAlarms()`）。
  final bool canExact;

  /// 期望触发时刻（UTC）。
  final DateTime? triggerAtUtc;

  /// 排期类型：`boundary` / `retry`。
  final String kind;

  /// 是否已在电池优化白名单（`isIgnoringBatteryOptimizations`）。
  /// `null` = 查不到（非 Android / 通道不可用）。
  final bool? batteryIgnoring;

  /// 失败原因（平台不可用 / 异常）。
  final String? error;

  const RuleRAlarmStatus({
    required this.scheduled,
    required this.exact,
    required this.canExact,
    this.triggerAtUtc,
    this.kind = 'boundary',
    this.batteryIgnoring,
    this.error,
  });

  /// 平台通道不可用（例如单测环境 / iOS）。
  factory RuleRAlarmStatus.unavailable({DateTime? triggerAt, String kind = 'boundary'}) =>
      RuleRAlarmStatus(
        scheduled: false,
        exact: false,
        canExact: false,
        triggerAtUtc: triggerAt,
        kind: kind,
        error: '闹钟通道不可用（非 Android 或插件未注册）',
      );

  @override
  String toString() => 'RuleRAlarmStatus(scheduled=$scheduled, exact=$exact, '
      'canExact=$canExact, at=$triggerAtUtc, kind=$kind, error=$error)';
}

/// 原生闹钟的 Dart 封装（MethodChannel，无第三方插件）。
///
/// 只注册在 UI isolate 上：4h 链条由原生 `RuleRAlarmReceiver` 自我延续
/// （见 Kotlin 侧注释），Dart 只负责「首次排期 + 查权限 + debug 测试闹钟」。
class RuleRAlarmChannel {
  static const MethodChannel channel =
      MethodChannel('com.example.tomapp/rule_r_alarm');

  /// 排一个指定时刻的闹钟。
  static Future<RuleRAlarmStatus> schedule(
    DateTime atUtc, {
    String kind = 'boundary',
  }) async {
    final at = atUtc.toUtc();
    try {
      final res = await channel.invokeMapMethod<String, Object?>('schedule', {
        'triggerAtMs': at.millisecondsSinceEpoch,
        'kind': kind,
      });
      return _fromMap(res, fallbackAt: at, fallbackKind: kind);
    } on MissingPluginException {
      return RuleRAlarmStatus.unavailable(triggerAt: at, kind: kind);
    } on PlatformException catch (e) {
      debugPrint('[RuleR] 排闹钟失败: ${e.code} ${e.message}');
      return RuleRAlarmStatus(
        scheduled: false,
        exact: false,
        canExact: false,
        triggerAtUtc: at,
        kind: kind,
        error: '${e.code}: ${e.message}',
      );
    }
  }

  /// 让原生按「pending 是否存在」自己决定排边界还是 10 分钟重试。
  static Future<RuleRAlarmStatus> scheduleNext() async {
    try {
      final res = await channel.invokeMapMethod<String, Object?>(
        'scheduleNextBoundary',
      );
      return _fromMap(res);
    } on MissingPluginException {
      return RuleRAlarmStatus.unavailable();
    } on PlatformException catch (e) {
      return RuleRAlarmStatus(
        scheduled: false,
        exact: false,
        canExact: false,
        error: '${e.code}: ${e.message}',
      );
    }
  }

  /// 仅 debug：排一个 [delaySeconds] 之后的测试闹钟（用来验收「进程被杀也能被拉起」）。
  static Future<RuleRAlarmStatus> scheduleTest({int delaySeconds = 300}) async {
    if (!kDebugMode) {
      return const RuleRAlarmStatus(
        scheduled: false,
        exact: false,
        canExact: false,
        kind: 'test',
        error: '仅 debug 构建可用',
      );
    }
    try {
      final res = await channel.invokeMapMethod<String, Object?>(
        'scheduleTest',
        {'delaySeconds': delaySeconds},
      );
      return _fromMap(res, fallbackKind: 'test');
    } on MissingPluginException {
      return RuleRAlarmStatus.unavailable(kind: 'test');
    } on PlatformException catch (e) {
      return RuleRAlarmStatus(
        scheduled: false,
        exact: false,
        canExact: false,
        kind: 'test',
        error: '${e.code}: ${e.message}',
      );
    }
  }

  /// 取消已排的闹钟。
  static Future<bool> cancel() async {
    try {
      final ok = await channel.invokeMethod<bool>('cancel');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 查询权限与排期状态。
  static Future<RuleRAlarmStatus> status() async {
    try {
      final res =
          await channel.invokeMapMethod<String, Object?>('status');
      return RuleRAlarmStatus(
        scheduled: res?['scheduled'] == true,
        exact: res?['canExact'] == true,
        canExact: res?['canExact'] == true,
        batteryIgnoring: res?['ignoringBatteryOptimizations'] as bool?,
        error: null,
      );
    } on MissingPluginException {
      return RuleRAlarmStatus.unavailable();
    } on PlatformException catch (e) {
      return RuleRAlarmStatus(
        scheduled: false,
        exact: false,
        canExact: false,
        error: '${e.code}: ${e.message}',
      );
    }
  }

  /// 打开系统的「电池优化 / 应用耗电管理」列表（用户在里面把我们设为不限制）。
  static Future<bool> openBatteryOptimizationSettings() async {
    try {
      final ok =
          await channel.invokeMethod<bool>('openBatteryOptimizationSettings');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 打开系统「闹钟与提醒」授权页（Android 12+ 精确闹钟权限）。
  static Future<bool> openExactAlarmSettings() async {
    try {
      final ok = await channel.invokeMethod<bool>('openExactAlarmSettings');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static RuleRAlarmStatus _fromMap(
    Map<String, Object?>? res, {
    DateTime? fallbackAt,
    String fallbackKind = 'boundary',
  }) {
    if (res == null) {
      return RuleRAlarmStatus.unavailable(
        triggerAt: fallbackAt,
        kind: fallbackKind,
      );
    }
    final atMs = (res['triggerAtMs'] as num?)?.toInt();
    return RuleRAlarmStatus(
      scheduled: res['scheduled'] == true,
      exact: res['exact'] == true,
      canExact: res['canExact'] == true,
      triggerAtUtc: atMs == null
          ? fallbackAt
          : DateTime.fromMillisecondsSinceEpoch(atMs, isUtc: true),
      kind: (res['kind'] as String?) ?? fallbackKind,
    );
  }
}
