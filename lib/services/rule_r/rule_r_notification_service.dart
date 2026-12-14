import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_message.dart';
import 'package:tomapp/utils/app_navigation.dart';

/// 规则 R 提醒的推送出口（抽象出来便于扫描器单测注入假实现）。
abstract class RuleRNotifier {
  /// 推送一条观察提醒；[observation.symbol] 作为通知 payload。
  Future<void> push(RuleRObservation observation);
}

/// 基于 `flutter_local_notifications` 的实现。
///
/// 复用现有高优先级渠道 `rebound_high`（历史上已创建、用户可能已在此渠道
/// 授予权限/调过声音），因此不新建独立渠道——避免再让用户配置一次通知渠道。
/// 渠道创建是幂等的（已存在则跳过）。
class RuleRNotificationService implements RuleRNotifier {
  static const String channelId = 'rebound_high';
  static const String channelName = '反弹强信号';
  static const String channelDesc = '高分反弹监控候选——响铃+震动提醒';

  final FlutterLocalNotificationsPlugin _plugin;

  bool _initialized = false;

  RuleRNotificationService({FlutterLocalNotificationsPlugin? plugin})
      : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  /// 初始化插件 + 创建渠道 + 注册点击回调。
  ///
  /// 点击回调：payload 只允许 `^[A-Z0-9]{5,20}$`（沿用
  /// [ReboundNotificationService] 的白名单校验），通过后跳 K 线。
  ///
  /// **后台 isolate 注意**：`flutter_background_service` 的 isolate 里没有 Activity，
  /// `requestNotificationsPermission()` 会抛
  /// `PlatformException(Attempt to invoke ... Context.checkPermission ... null object reference)`
  /// （插件持有的 context 为空）。真机实测就是这条把推送整条打挂的，所以：
  /// - 权限请求与渠道创建都各自 try/catch（失败只记日志，不影响 show）；
  /// - `_initialized` 在 show 之前就置 true，别让权限失败挡住推送本身。
  Future<void> initialize() async {
    if (_initialized) return;

    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android != null) {
      try {
        await android.createNotificationChannel(
          AndroidNotificationChannel(
            channelId,
            channelName,
            description: channelDesc,
            importance: Importance.max,
            playSound: true,
            enableVibration: true,
            vibrationPattern: Int64List.fromList([0, 500, 200, 500]),
          ),
        );
      } catch (e) {
        // 后台 isolate 里 context 可能为空；渠道通常已由 UI isolate 建好
        debugPrint('[RuleR] 创建通知渠道失败（后台 isolate 正常现象）: $e');
      }
    }

    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosInit = DarwinInitializationSettings();
    const initSettings =
        InitializationSettings(android: androidInit, iOS: iosInit);

    await _plugin.initialize(
      initSettings,
      onDidReceiveNotificationResponse: (NotificationResponse response) {
        final payload = response.payload;
        if (payload == null || payload.isEmpty) return;
        if (kDebugMode) {
          debugPrint('[RuleR] 通知点击 payload=$payload');
        }
        if (_isValidSymbol(payload)) {
          AppNavigation.navigateToKline(payload);
        }
      },
    );

    // 从这里开始就可以 show 了，权限请求不再阻塞推送
    _initialized = true;

    try {
      await android?.requestNotificationsPermission();
    } catch (e) {
      // 后台 isolate 没有 Activity，这一步必然失败；权限由 UI isolate 负责请求
      debugPrint('[RuleR] 请求通知权限失败（后台 isolate 正常现象）: $e');
    }
  }

  @override
  Future<void> push(RuleRObservation observation) async {
    if (!_initialized) {
      await initialize();
    }

    const androidDetails = AndroidNotificationDetails(
      channelId,
      channelName,
      channelDescription: channelDesc,
      importance: Importance.max,
      priority: Priority.high,
      enableVibration: true,
      playSound: true,
      icon: '@mipmap/ic_launcher',
      styleInformation: BigTextStyleInformation(''),
      visibility: NotificationVisibility.public,
    );

    await _plugin.show(
      observation.symbol.hashCode,
      RuleRMessage.title,
      RuleRMessage.buildBody(observation),
      const NotificationDetails(android: androidDetails),
      payload: observation.symbol,
    );
  }

  /// payload 白名单校验：仅大写字母 + 数字，长度 5–20。
  bool _isValidSymbol(String symbol) {
    return RegExp(r'^[A-Z0-9]{5,20}$').hasMatch(symbol);
  }
}

/// 规则 R 的**状态**通知（网络暂停 / 恢复）。
///
/// 刻意与观察提醒分开：观察提醒走响铃渠道 `rebound_high`（要抓注意力），
/// 而「暂停 / 恢复」只是状态告知，走独立的**普通渠道**（无声、无震动），
/// 避免一条「网络未就绪」把用户半夜吵醒。
class RuleRStatusNotifier {
  static const String channelId = 'rule_r_status';
  static const String channelName = '观察提醒状态';
  static const String channelDesc = '规则 R 观察提醒的暂停/恢复提示（无声）';

  static const String pausedTitle = '观察提醒暂停：网络未就绪';
  static const String resumedTitle = '观察提醒已恢复';

  /// 稳定 id，反复暂停/恢复只覆盖同一条，不堆一堆通知。
  static const int notificationId = 20261213;

  final FlutterLocalNotificationsPlugin _plugin;
  bool _initialized = false;

  RuleRStatusNotifier({FlutterLocalNotificationsPlugin? plugin})
      : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  Future<void> initialize() async {
    if (_initialized) return;
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android != null) {
      try {
        await android.createNotificationChannel(
          const AndroidNotificationChannel(
            channelId,
            channelName,
            description: channelDesc,
            importance: Importance.defaultImportance,
            playSound: false,
            enableVibration: false,
          ),
        );
      } catch (e) {
        debugPrint('[RuleR] 创建状态通知渠道失败（后台 isolate 正常现象）: $e');
      }
    }
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosInit = DarwinInitializationSettings();
    await _plugin.initialize(
      const InitializationSettings(android: androidInit, iOS: iosInit),
    );
    _initialized = true;
    try {
      await android?.requestNotificationsPermission();
    } catch (e) {
      debugPrint('[RuleR] 请求通知权限失败（后台 isolate 正常现象）: $e');
    }
  }

  /// 「暂停」：连续 [RuleRNetworkHealth.failureThreshold] 次完整扫描全失败后推一次。
  Future<void> pushPaused({int consecutiveFailures = 2}) async {
    if (!_initialized) await initialize();
    await _plugin.show(
      notificationId,
      pausedTitle,
      '连续 $consecutiveFailures 次扫描请求全部失败（DNS/TLS 超时）。'
          '请确认代理已开启并把 TomApp 纳入代理范围；恢复后会自动继续。',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          channelDescription: channelDesc,
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          playSound: false,
          enableVibration: false,
          icon: '@mipmap/ic_launcher',
          styleInformation: BigTextStyleInformation(''),
        ),
      ),
    );
  }

  /// 「恢复」：带恢复后第一根被补扫的 bar 时间（UTC+8）。
  Future<void> pushResumed({DateTime? barOpenTimeUtc}) async {
    if (!_initialized) await initialize();
    final barText = barOpenTimeUtc == null
        ? ''
        : '，已补扫 ${RuleRMessage.formatEventTimeUtc8(barOpenTimeUtc)} 那根 4h';
    await _plugin.show(
      notificationId,
      resumedTitle,
      '网络已就绪$barText。观察提醒继续运行。',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          channelDescription: channelDesc,
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          playSound: false,
          enableVibration: false,
          icon: '@mipmap/ic_launcher',
          styleInformation: BigTextStyleInformation(''),
        ),
      ),
    );
  }
}
