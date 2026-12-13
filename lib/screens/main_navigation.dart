import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'home_screen.dart';
import 'funding_screen.dart';
import 'long_short_screen.dart';
import 'pump_screen.dart';
import 'profile_screen.dart';
import 'rebound_dashboard_screen.dart';
import '../services/funding_rate_provider.dart';
import '../services/funding_rate_settings.dart';
import '../providers/market_overview_provider.dart';
import '../services/theme_provider.dart' show AppColors;
import '../services/contract_sync_settings.dart';
import '../services/contract_sync_service.dart';

/// App 生命周期对轮询的处置（纯函数，便于单测）。
///
/// 关键规则：**只在 paused/detached 与 resumed 时动定时器**。
/// `inactive` 会在下拉通知栏、来电横幅、多任务预览时频繁触发；
/// 对它做起停会让定时器抖动，反而更耗电。
enum PollingAction { pause, resume, none }

PollingAction pollingActionFor(AppLifecycleState state) {
  switch (state) {
    case AppLifecycleState.paused:
    case AppLifecycleState.detached:
      return PollingAction.pause;
    case AppLifecycleState.resumed:
      return PollingAction.resume;
    case AppLifecycleState.inactive:
    case AppLifecycleState.hidden:
      return PollingAction.none;
  }
}

/// 主导航页面 - 带底部导航栏
class MainNavigation extends StatefulWidget {
  const MainNavigation({super.key});

  @override
  State<MainNavigation> createState() => _MainNavigationState();
}

class _MainNavigationState extends State<MainNavigation>
    with WidgetsBindingObserver {
  int _currentIndex = 0;

  // 在 initState 的 postFrame 里取一次，dispose 时不再碰 BuildContext
  // （在 dispose 里 context.read 是未定义行为，旧代码靠 try/catch 掩盖）。
  FundingRateProvider? _fundingProvider;
  MarketOverviewProvider? _overviewProvider;
  FundingRateSettings? _fundingSettings;

  Widget _buildScreen(int index) {
    switch (index) {
      case 0:
        return const HomeScreen();
      case 1:
        return const FundingScreen();
      case 2:
        return const LongShortScreen();
      case 3:
        return const PumpScreen();
      case 4:
        return const ProfileScreen();
      case 5:
        return const ReboundDashboardScreen();
      default:
        return const HomeScreen();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 初始化费率设置并启动自动更新
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _fundingProvider = context.read<FundingRateProvider>();
      _overviewProvider = context.read<MarketOverviewProvider>();
      _fundingSettings = context.read<FundingRateSettings>();
      _initFundingRateUpdate();
      _initContractSync();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (pollingActionFor(state)) {
      case PollingAction.pause:
        _overviewProvider?.pauseAutoRefresh();
        _fundingProvider?.stopPeriodicUpdate();
      case PollingAction.resume:
        _overviewProvider?.resumeAutoRefresh();
        if (_fundingSettings?.autoUpdateEnabled ?? false) {
          _fundingProvider?.startPeriodicUpdate();
        }
      case PollingAction.none:
        break;
    }
  }

  Future<void> _initFundingRateUpdate() async {
    final settings = context.read<FundingRateSettings>();
    await settings.load();
    if (!mounted) return;
    if (settings.autoUpdateEnabled) {
      context.read<FundingRateProvider>().startPeriodicUpdate();
    }
  }

  /// 切 tab 会重建页面：`KeyedSubtree` 用当前 index 做 key，旧页面因此被 dispose。
  ///
  /// 这是有意的取舍——扫描器/WS 随页面离开而停止（省电），代价是页面状态与
  /// 首屏等待（「反弹」页每次回来都要重新扫描一轮）。
  /// 若要保活，请改成 `IndexedStack` **并**给每个页面加可见性门控，
  /// 只保活不加门控会让 6 套轮询同时跑，电量更差。
  Widget _buildCurrentPage() {
    return KeyedSubtree(
      key: ValueKey(_currentIndex),
      child: _buildScreen(_currentIndex),
    );
  }

  Future<void> _initContractSync() async {
    final syncSettings = context.read<ContractSyncSettings>();
    if (syncSettings.autoSyncEnabled) {
      await ContractSyncService.instance.startSync();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      body: _buildCurrentPage(),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          color: isDark ? AppColors.surface : Colors.white,
          border: Border(
            top: BorderSide(
              color: isDark ? AppColors.border : Colors.grey.shade300,
              width: 1,
            ),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.05),
              blurRadius: 10,
              offset: const Offset(0, -2),
            ),
          ],
        ),
        child: BottomNavigationBar(
          currentIndex: _currentIndex,
          onTap: (index) {
            setState(() {
              _currentIndex = index;
            });
          },
          type: BottomNavigationBarType.fixed,
          backgroundColor: Colors.transparent,
          elevation: 0,
          selectedItemColor: AppColors.primary,
          unselectedItemColor: isDark ? AppColors.onSurfaceVariant : Colors.grey.shade500,
          selectedFontSize: 12,
          unselectedFontSize: 12,
          selectedLabelStyle: const TextStyle(
            fontWeight: FontWeight.w600,
          ),
          items: const [
            BottomNavigationBarItem(
              icon: Icon(Icons.home_outlined),
              activeIcon: Icon(Icons.home),
              label: '首页',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.show_chart),
              activeIcon: Icon(Icons.show_chart),
              label: '资费',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.pie_chart_outline),
              activeIcon: Icon(Icons.pie_chart),
              label: '多空',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.local_fire_department_outlined),
              activeIcon: Icon(Icons.local_fire_department),
              label: '快速',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.person_outline),
              activeIcon: Icon(Icons.person),
              label: '我',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.trending_up),
              activeIcon: Icon(Icons.trending_up),
              label: '反弹',
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // 停止费率自动更新（用 initState 里缓存的引用，不再在 dispose 里碰 context）
    _fundingProvider?.stopPeriodicUpdate();
    _overviewProvider?.pauseAutoRefresh();
    super.dispose();
  }
}
