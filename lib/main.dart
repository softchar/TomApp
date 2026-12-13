import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter/foundation.dart';
import 'services/funding_rate_provider.dart';
import 'services/theme_provider.dart' hide AppColors, AppTextStyles, AppSpacing, AppRadius;
import 'services/theme_provider.dart' show AppColors, AppTextStyles, AppSpacing, AppRadius, ThemeProvider;
import 'services/long_short_provider.dart';
import 'services/binance_api_service.dart';
import 'services/retention_policy.dart';
import 'services/pump_background_service.dart';
import 'services/pump_alert_service.dart';
import 'services/binance_websocket_manager.dart';
import 'package:tomapp/services/pump_analytics_service.dart';
import 'package:tomapp/services/pump_config_service.dart';
import 'package:tomapp/services/pump_repository.dart' show RepositoryFactory;
import 'package:tomapp/models/pump_model.dart';
import 'package:tomapp/models/pump_history_model.dart';
import 'services/funding_rate_settings.dart';
import 'services/exchange_info_service.dart';
import 'services/favorite_service.dart';
import 'providers/pump_list_provider.dart';
import 'providers/kline_provider.dart';
import 'providers/market_overview_provider.dart';
import 'providers/rebound_score_provider.dart';
import 'providers/alert_settings_provider.dart';
import 'providers/backtest_provider.dart';
import 'services/contract_sync_settings.dart';
import 'screens/main_navigation.dart';
import 'utils/app_navigation.dart';
import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_background_service_android/flutter_background_service_android.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_network_probe.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_runner.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';
import 'package:tomapp/services/ai/ai_settings.dart';
import 'package:tomapp/providers/ai_analysis_provider.dart';

// Pump检测器 (简化版用于后台服务)
class _PricePoint {
  final double price;
  final DateTime timestamp;
  _PricePoint({required this.price, required this.timestamp});
}

class _PumpDetector {
  final double threshold;
  final int cooldownMinutes = 1;
  final Map<String, List<_PricePoint>> _priceHistory = {};
  final Map<String, DateTime> _lastNotificationTime = {};

  _PumpDetector({this.threshold = 2.0});

  void addPricePoint(String symbol, double price, DateTime timestamp) {
    _priceHistory.putIfAbsent(symbol, () => []);
    _priceHistory[symbol]!.add(_PricePoint(price: price, timestamp: timestamp));
    _cleanupOldPoints(symbol, timestamp);
  }

  Map<String?, double>? checkAll(Map<String, double> currentPrices, DateTime timestamp) {
    final Map<String?, double> pumps = {};

    for (final entry in currentPrices.entries) {
      final symbol = entry.key;
      final price = entry.value;

      if (_isInCooldown(symbol, timestamp)) {
        continue;
      }

      addPricePoint(symbol, price, timestamp);

      final change = _calculate1MinChange(symbol, timestamp);
      if (change != null && change > threshold) {
        pumps[symbol] = change;
        _lastNotificationTime[symbol] = timestamp;
      }
    }

    return pumps.isEmpty ? null : pumps;
  }

  double? _calculate1MinChange(String symbol, DateTime currentTime) {
    final points = _priceHistory[symbol];
    if (points == null || points.length < 2) return null;

    final oneMinuteAgo = currentTime.subtract(const Duration(minutes: 1));
    _PricePoint? baselinePoint;

    for (final point in points) {
      if (point.timestamp.isBefore(oneMinuteAgo) || point.timestamp.isAtSameMomentAs(oneMinuteAgo)) {
        baselinePoint = point;
      } else {
        break;
      }
    }

    if (baselinePoint == null) return null;

    return ((points.last.price - baselinePoint.price) / baselinePoint.price) * 100;
  }

  bool _isInCooldown(String symbol, DateTime currentTime) {
    final lastNotified = _lastNotificationTime[symbol];
    if (lastNotified == null) return false;
    return currentTime.difference(lastNotified).inMinutes < cooldownMinutes;
  }

  void _cleanupOldPoints(String symbol, DateTime currentTime) {
    final cutoff = currentTime.subtract(const Duration(minutes: 2));
    _priceHistory[symbol]!.removeWhere((p) => p.timestamp.isBefore(cutoff));
  }
}

// 后台服务回调 - 必须是顶层函数
@pragma('vm:entry-point')
Future<void> callbackDispatcher(ServiceInstance service) async {
  debugPrint('🔧 callbackDispatcher: 后台服务回调已启动');

  final FlutterLocalNotificationsPlugin notifications = FlutterLocalNotificationsPlugin();
  const initializationSettingsAndroid = AndroidInitializationSettings('@mipmap/ic_launcher');
  const initializationSettings = InitializationSettings(android: initializationSettingsAndroid);
  await notifications.initialize(initializationSettings);

  debugPrint('🔧 callbackDispatcher: 通知插件已初始化');

  if (service is AndroidServiceInstance) {
    // 立即设置为前台服务，确保在后台继续运行
    service.setAsForegroundService();
    debugPrint('🔧 callbackDispatcher: 已设置为前台服务');

    service.on('setAsForeground').listen((event) {
      service.setAsForegroundService();
    });

    service.on('setAsBackground').listen((event) {
      service.setAsBackgroundService();
    });
  }

  service.on('stop').listen((event) {
    debugPrint('🔧 callbackDispatcher: 收到停止信号');
    service.stopSelf();
  });

  // 加载 PumpConfig 获取阈值配置
  final pumpConfig = PumpConfig();
  await pumpConfig.load();
  final pumpDetector = _PumpDetector(threshold: pumpConfig.baseThreshold);
  debugPrint('🔧 callbackDispatcher: PumpDetector 已创建，阈值: ${pumpConfig.baseThreshold}%');

  // ─── 规则 R 观察提醒（只读扫描 + 本地通知，不下单）───────────
  // 调度：4h 收盘后 60–120s 扫一次，靠「上次扫过的 4h 根」去重/补扫，
  // 不使用秒级 Timer.periodic 直接发请求（历史上导致过通知洪水 + 被 MIUI 杀）。
  final ruleRStore = RuleRStore();
  final ruleRRunner = RuleRRunner(
    store: ruleRStore,
    scanner: RuleRScanner(
      dataSource: FapiRuleRDataSource(),
      store: ruleRStore,
      notifier: RuleRNotificationService(),
    ),
  );
  debugPrint('🔧 callbackDispatcher: 规则 R 扫描器已就绪');

  // 回撤分析依赖较重，放在循环外只构造一次（每 60s 调用时复用）。
  PumpAnalyticsService? pullbackAnalytics;
  try {
    pullbackAnalytics = PumpAnalyticsService(
      repository: RepositoryFactory.create(),
      config: pumpConfig,
    );
  } catch (e) {
    debugPrint('[Pullback] 分析器构造失败: $e');
  }

  // 历史表保留：PumpHistory 只有写入没有裁剪，长期会单调增长。
  // 用墙钟间隔（默认一天一次）而不是 tick 计数——服务重启会重置 tick。
  DateTime? lastPruneAt;

  Timer.periodic(const Duration(seconds: 5), (timer) async {
    // 心跳日志只在 debug 打：release 下 debugPrint 仍会写 logcat，
    // 5 秒一条 = 一天 1.7 万行，纯噪音。
    if (kDebugMode) {
      debugPrint('🔧 callbackDispatcher: 定时器触发 #${timer.tick}');
    }

    // 只在第一次更新通知，之后不再更新以避免通知重复弹出
    if (timer.tick == 1 && service is AndroidServiceInstance) {
      service.setForegroundNotificationInfo(
        title: 'TomApp',
        content: '后台监控运行中',
      );
    }

    // 规则 R：每 5s 只做一次纯内存的「到点了吗」判断，真正扫描每 4h 一次
    try {
      await ruleRRunner.tick(DateTime.now().toUtc());
    } catch (e) {
      debugPrint('[RuleR] tick 异常: $e');
    }

    // 每 12 个周期（约 1 分钟）执行一次回撤分析
    if (timer.tick % 12 == 0 && pullbackAnalytics != null) {
      try {
        await pullbackAnalytics.analyzePullbacks();
        // 顺带做历史表保留（一天一次，见 RetentionPolicy）。
        final now = DateTime.now();
        if (RetentionPolicy.isDue(lastPruneAt, now)) {
          lastPruneAt = now;
          await pullbackAnalytics.cleanOldData();
        }
      } catch (e) {
        debugPrint('回撤分析/历史清理失败: $e');
      }
    }

    // HTTP 轮询获取所有合约价格
    try {
      final response = await http.get(
        Uri.parse('${BinanceApiService.currentBaseUrl}/fapi/v1/ticker/price'),
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        final List<dynamic> data = json.decode(response.body);
        final Map<String, double> prices = {};

        for (final item in data) {
          final symbol = item['symbol'] as String?;
          final priceStr = item['price'] as String?;
          if (symbol != null && priceStr != null && symbol.endsWith('USDT')) {
            prices[symbol] = double.tryParse(priceStr) ?? 0.0;
          }
        }

        debugPrint('🔧 callbackDispatcher: 获取到 ${prices.length} 个合约价格');

        // 检测快速上涨
        final pumps = pumpDetector.checkAll(prices, DateTime.now());
        if (pumps != null) {
          debugPrint('🔧 callbackDispatcher: 检测到 ${pumps.length} 个快速上涨');
          final repository = RepositoryFactory.create();

          for (final entry in pumps.entries) {
            final symbol = entry.key;
            final change = entry.value;
            if (symbol != null) {
              debugPrint('🚀 检测到快速上涨: $symbol +${change.toStringAsFixed(2)}%');

              // 保存到数据库
              try {
                final price = prices[symbol] ?? 0.0;
                final pumpModel = PumpModel(
                  symbol: symbol,
                  priceChange: change,
                  triggerTime: DateTime.now(),
                  currentPrice: price,
                );
                final historyModel = PumpHistoryModel.fromPumpModel(
                  pumpModel,
                  strategyType: 'BackgroundService',
                  cooldownMinutes: 1,
                );
                await repository.save(historyModel);
                debugPrint('💾 已保存快速上涨记录: $symbol');
              } catch (e) {
                debugPrint('❌ 保存快速上涨记录失败: $e');
              }

              await notifications.show(
                symbol.hashCode,
                '',
                '$symbol 快速上涨 ${change.toStringAsFixed(2)}%',
                const NotificationDetails(
                  android: AndroidNotificationDetails(
                    'pump_alerts',
                    '快速上涨提醒',
                    channelDescription: '检测到币种快速上涨',
                    importance: Importance.high,
                    priority: Priority.high,
                  ),
                ),
              );
            }
          }
        }
      } else {
        debugPrint('🔧 callbackDispatcher: API 请求失败，状态码 ${response.statusCode}');
      }
    } catch (e) {
      debugPrint('🔧 callbackDispatcher: 获取价格失败: $e');
    }
  });
}

// ============================================
// API 配置区域
// ============================================
void configureApi() {
  // 如果在中国大陆无法直接访问 Binance API，请设置代理服务器地址
  // 部署代理服务器请参考: proxy_server/README.md

  // 示例代理地址（替换为你自己的代理服务器地址）：
  // BinanceApiService.setCustomBaseUrl('https://your-proxy.com/api');

  // Cloudflare Workers 示例：
  // BinanceApiService.setCustomBaseUrl('https://your-worker.workers.dev/api');

  // 默认使用官方 API（需要能访问 fapi.binance.com）
  BinanceApiService.resetBaseUrl();
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 配置 API
  configureApi();

  // 立即启动 App，不阻塞主线程
  runApp(const MyApp());

  // 以下初始化延迟到 runApp 之后，避免 ANR
  _deferredInit();
}

/// 延迟初始化：后台服务、收藏等非 UI 关键操作
/// 不阻塞主线程，出错也不会影响 App 启动
Future<void> _deferredInit() async {
  try {
    // 初始化收藏服务
    await FavoriteService().initialize();
  } catch (e) {
    debugPrint('收藏服务初始化失败: $e');
  }

  try {
    // Initialize contract sync settings
    await ContractSyncSettings.instance.init();
  } catch (e) {
    debugPrint('合约同步设置初始化失败: $e');
  }

  // 给 UI 一点渲染时间，再启动后台服务
  await Future.delayed(const Duration(seconds: 2));

  try {
    // 初始化并启动后台快速上涨检测服务
    final backgroundService = PumpBackgroundService.instance;
    await backgroundService.initialize(onStart: callbackDispatcher);
    await backgroundService.start();

    // 验证服务是否正在运行
    final isRunning = await backgroundService.isRunning;
    debugPrint('PumpBackgroundService 启动状态: $isRunning');

    if (!isRunning) {
      debugPrint('警告: 后台服务启动失败，请检查权限配置');
    }
  } catch (e) {
    debugPrint('后台服务启动失败: $e');
  }

  // ⚠ 顺序很重要：通知初始化会触发 Android 13+ 的通知权限弹窗，
  // `requestNotificationsPermission()` 会一直 await 到用户点击。
  // 若放在上面（后台服务启动之前），首次安装时用户不点，后台扫描就永远不启动
  // （真机实测过：pm clear 后启动，服务卡在权限弹窗后面）。
  try {
    // 规则 R：在 UI isolate 里初始化通知渠道并注册「点击跳 K 线」回调
    // （后台 isolate 只负责 show；点击回调需要 UI isolate 的 navigator）
    await RuleRNotificationService().initialize();
  } catch (e) {
    debugPrint('规则 R 通知初始化失败: $e');
  }

  // 规则 R 网络探针：仅 debug，把 DNS/HTTP/TLS 实测结果打进 logcat
  // （开发机连不上 fapi，只有设备能验证 App 自己的网络栈）。
  // 放在最后：最坏情况下它有 15s 超时，不能挡后台服务。
  if (kDebugMode) {
    try {
      await RuleRNetworkProbe.run();
    } catch (e) {
      debugPrint('[RuleR] probe 异常: $e');
    }
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => FundingRateSettings()),
        ChangeNotifierProxyProvider<FundingRateSettings, FundingRateProvider>(
          create: (context) => FundingRateProvider(
            settings: context.read<FundingRateSettings>(),
          ),
          update: (_, settings, previous) =>
              previous ?? FundingRateProvider(settings: settings),
        ),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ChangeNotifierProvider(create: (_) => LongShortProvider()),
        ChangeNotifierProvider(create: (_) => PumpAlertService.instance.store),
        ChangeNotifierProvider(create: (_) => BinanceWebSocketManager()),
        ChangeNotifierProvider(create: (_) => PumpConfig()..load()),
        ChangeNotifierProvider(
          create: (_) => PumpListProvider(
            repository: RepositoryFactory.create(),
            config: PumpConfig(),
          ),
        ),
        ChangeNotifierProvider(
          create: (_) => KlineProvider(),
        ),
        ChangeNotifierProvider(
          create: (_) => MarketOverviewProvider(),
        ),
        ChangeNotifierProvider(
          create: (_) => ExchangeInfoService.instance,
        ),
        ChangeNotifierProvider(
          create: (_) => ContractSyncSettings()..load(),
        ),
        // Phase 3：反弹监控评分 Provider（编排器由 Phase 4 看板按需启动，
        // 避免 app 启动时建立 1600 路 WS 连接）
        ChangeNotifierProvider(
          create: (_) => ReboundScoreProvider(),
        ),
        // Phase 5：反弹提醒设置 Provider（TF 开关 + 阈值）
        ChangeNotifierProvider(
          create: (_) {
            final p = AlertSettingsProvider();
            p.load(); // 异步持久化加载，不阻塞 create 返回
            return p;
          },
        ),
        // Phase 6：回测验证 Provider
        ChangeNotifierProvider(
          create: (_) => BacktestProvider(),
        ),
        // AI 解读：设置（key/模型/预算）+ 编排 Provider。
        // 仅当用户在看板点「AI 解读」时才发请求，不参与后台扫描。
        ChangeNotifierProvider(create: (_) => AiSettings()..load()),
        ChangeNotifierProvider(
          create: (context) =>
              AiAnalysisProvider(settings: context.read<AiSettings>()),
        ),
      ],
      child: Consumer<ThemeProvider>(
        builder: (context, themeProvider, child) {
          return MaterialApp(
            title: '币安合约费率',
            debugShowCheckedModeBanner: false,
            navigatorKey: AppNavigation.navigatorKey,
            theme: _buildLightTheme(),
            darkTheme: _buildDarkTheme(),
            themeMode: themeProvider.themeMode,
            home: const MainNavigation(),
          );
        },
      ),
    );
  }

  /// 构建亮色主题
  ThemeData _buildLightTheme() {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,

      // Color scheme based on TomApp design system
      colorScheme: ColorScheme.light(
        primary: AppColors.primary,
        onPrimary: AppColors.onPrimary,
        primaryContainer: AppColors.primaryContainer,
        onPrimaryContainer: AppColors.onPrimaryContainer,
        secondary: AppColors.secondary,
        onSecondary: AppColors.onSecondary,
        tertiary: AppColors.accent,
        onTertiary: AppColors.onAccent,
        surface: AppColors.surface,
        onSurface: AppColors.onSurface,
        surfaceVariant: AppColors.surfaceVariant,
        onSurfaceVariant: AppColors.onSurfaceVariant,
        error: AppColors.destructive,
        onError: Colors.white,
        outline: AppColors.border,
      ),

      // Scaffold background
      scaffoldBackgroundColor: const Color(0xFFF8FAFC),

      // AppBar theme
      appBarTheme: AppBarTheme(
        centerTitle: true,
        elevation: 0,
        backgroundColor: Colors.white,
        foregroundColor: AppColors.textPrimary,
        iconTheme: const IconThemeData(color: AppColors.textPrimary),
        titleTextStyle: AppTextStyles.headingMedium.copyWith(
          color: AppColors.textPrimary,
        ),
        actionsIconTheme: const IconThemeData(color: AppColors.textSecondary),
      ),

      // Card theme
      cardTheme: CardThemeData(
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          side: const BorderSide(color: AppColors.border, width: 1),
        ),
        color: Colors.white,
        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 0),
      ),

      // Input decoration theme
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: AppColors.surfaceVariant.withOpacity(0.3),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: const BorderSide(color: AppColors.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: const BorderSide(color: AppColors.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: const BorderSide(color: AppColors.primary, width: 2),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: 12,
        ),
        hintStyle: AppTextStyles.bodyMedium.copyWith(
          color: AppColors.textTertiary,
        ),
      ),

      // Icon theme
      iconTheme: const IconThemeData(
        color: AppColors.textSecondary,
        size: 24,
      ),

      // Text theme
      textTheme: TextTheme(
        displayLarge: AppTextStyles.headingLarge.copyWith(
          color: AppColors.textPrimary,
        ),
        displayMedium: AppTextStyles.headingMedium.copyWith(
          color: AppColors.textPrimary,
        ),
        displaySmall: AppTextStyles.headingSmall.copyWith(
          color: AppColors.textPrimary,
        ),
        bodyLarge: AppTextStyles.bodyLarge.copyWith(
          color: AppColors.textPrimary,
        ),
        bodyMedium: AppTextStyles.bodyMedium.copyWith(
          color: AppColors.textPrimary,
        ),
        bodySmall: AppTextStyles.bodySmall.copyWith(
          color: AppColors.textSecondary,
        ),
        labelLarge: AppTextStyles.labelLarge.copyWith(
          color: AppColors.textPrimary,
        ),
        labelMedium: AppTextStyles.labelMedium.copyWith(
          color: AppColors.textSecondary,
        ),
        labelSmall: AppTextStyles.labelSmall.copyWith(
          color: AppColors.textTertiary,
        ),
      ),

      // Bottom navigation bar theme
      bottomNavigationBarTheme: BottomNavigationBarThemeData(
        backgroundColor: Colors.white,
        selectedItemColor: AppColors.primary,
        unselectedItemColor: AppColors.textTertiary,
        selectedLabelStyle: AppTextStyles.labelMedium,
        unselectedLabelStyle: AppTextStyles.labelMedium,
        type: BottomNavigationBarType.fixed,
        elevation: 8,
      ),

      // Divider theme
      dividerTheme: const DividerThemeData(
        color: AppColors.divider,
        thickness: 1,
        space: 1,
      ),

      // Floating action button theme
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: AppColors.accent,
        foregroundColor: AppColors.onAccent,
        elevation: 4,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
      ),
    );
  }

  /// 构建暗色主题
  ThemeData _buildDarkTheme() {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,

      // Color scheme based on TomApp design system
      colorScheme: ColorScheme.dark(
        primary: AppColors.primary,
        onPrimary: AppColors.onPrimary,
        secondary: AppColors.secondary,
        onSecondary: AppColors.onSecondary,
        tertiary: AppColors.accent,
        onTertiary: AppColors.onAccent,
        surface: AppColors.surface,
        onSurface: AppColors.onSurface,
        surfaceVariant: AppColors.surfaceVariant,
        onSurfaceVariant: AppColors.onSurfaceVariant,
        error: AppColors.destructive,
        onError: Colors.white,
        outline: AppColors.border,
      ),

      // Scaffold background - deep dark blue
      scaffoldBackgroundColor: AppColors.background,

      // AppBar theme
      appBarTheme: AppBarTheme(
        centerTitle: true,
        elevation: 0,
        backgroundColor: AppColors.surface,
        foregroundColor: AppColors.onSurface,
        iconTheme: const IconThemeData(color: AppColors.onSurface),
        titleTextStyle: AppTextStyles.headingMedium.copyWith(
          color: AppColors.onSurface,
        ),
        actionsIconTheme: const IconThemeData(color: AppColors.onSurfaceVariant),
      ),

      // Card theme
      cardTheme: CardThemeData(
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          side: const BorderSide(color: AppColors.border, width: 1),
        ),
        color: AppColors.surfaceVariant,
        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 0),
      ),

      // Input decoration theme
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: AppColors.surfaceVariant,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: const BorderSide(color: AppColors.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: const BorderSide(color: AppColors.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: const BorderSide(color: AppColors.primary, width: 2),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: 12,
        ),
        hintStyle: AppTextStyles.bodyMedium.copyWith(
          color: AppColors.textTertiary,
        ),
      ),

      // Icon theme
      iconTheme: const IconThemeData(
        color: AppColors.onSurfaceVariant,
        size: 24,
      ),

      // Text theme
      textTheme: TextTheme(
        displayLarge: AppTextStyles.headingLarge.copyWith(
          color: AppColors.onSurface,
        ),
        displayMedium: AppTextStyles.headingMedium.copyWith(
          color: AppColors.onSurface,
        ),
        displaySmall: AppTextStyles.headingSmall.copyWith(
          color: AppColors.onSurface,
        ),
        bodyLarge: AppTextStyles.bodyLarge.copyWith(
          color: AppColors.onSurface,
        ),
        bodyMedium: AppTextStyles.bodyMedium.copyWith(
          color: AppColors.onSurface,
        ),
        bodySmall: AppTextStyles.bodySmall.copyWith(
          color: AppColors.onSurfaceVariant,
        ),
        labelLarge: AppTextStyles.labelLarge.copyWith(
          color: AppColors.onSurface,
        ),
        labelMedium: AppTextStyles.labelMedium.copyWith(
          color: AppColors.onSurfaceVariant,
        ),
        labelSmall: AppTextStyles.labelSmall.copyWith(
          color: AppColors.textTertiary,
        ),
      ),

      // Bottom navigation bar theme
      bottomNavigationBarTheme: BottomNavigationBarThemeData(
        backgroundColor: AppColors.surface,
        selectedItemColor: AppColors.primary,
        unselectedItemColor: AppColors.onSurfaceVariant,
        selectedLabelStyle: AppTextStyles.labelMedium,
        unselectedLabelStyle: AppTextStyles.labelMedium,
        type: BottomNavigationBarType.fixed,
        elevation: 8,
      ),

      // Divider theme
      dividerTheme: const DividerThemeData(
        color: AppColors.divider,
        thickness: 1,
        space: 1,
      ),

      // Floating action button theme
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: AppColors.accent,
        foregroundColor: AppColors.onAccent,
        elevation: 4,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
      ),
    );
  }
}
