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
  Future<void> initialize() async {
    if (_initialized) return;

    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android != null) {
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

    await android?.requestNotificationsPermission();

    _initialized = true;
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
