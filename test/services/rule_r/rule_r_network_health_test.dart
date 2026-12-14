import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_network_health.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_runner.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

/// 全失败数据源：模拟代理关掉 / 飞行模式（DNS+TLS 全超时）。
class DeadSource implements RuleRDataSource {
  int klineCalls = 0;

  @override
  Future<List<RuleRTicker>> fetchTickers24h() async {
    throw Exception('ticker timeout');
  }

  @override
  Future<Map<String, RuleRSymbolFilter>> fetchExchangeInfo() async {
    throw Exception('exchangeInfo timeout');
  }

  @override
  Future<List<RuleRBar>> fetch4hKlines(String symbol, {int limit = 182}) async {
    klineCalls++;
    throw Exception('klines timeout $symbol');
  }
}

class SilentNotifier implements RuleRNotifier {
  @override
  Future<void> push(RuleRObservation observation) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RuleRStore store;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store = RuleRStore();
  });

  RuleRScanOutcome down({int ok = 0, int failed = 8, DateTime? bar}) =>
      RuleRScanOutcome(
        phase: 'start',
        barOpenTimeUtc: bar ?? DateTime.utc(2026, 12, 13, 8),
        requests: ok + failed,
        requestsOk: ok,
        requestsFailed: failed,
        networkDown: true,
      );

  RuleRScanOutcome healthy({
    int ok = 100,
    DateTime? bar,
    bool completed = false,
  }) =>
      RuleRScanOutcome(
        phase: 'start',
        barOpenTimeUtc: bar ?? DateTime.utc(2026, 12, 13, 8),
        requests: ok,
        requestsOk: ok,
        completed: completed,
      );

  group('RuleRNetworkHealth 失败计数与通知去抖', () {
    test('单次失败不提示（阈值 2）', () async {
      var paused = 0;
      var resumed = 0;
      final health = RuleRNetworkHealth(
        store: store,
        onPaused: (_) async => paused++,
        onResumed: (_) async => resumed++,
      );

      final action = await health.recordScan(
        down(),
        nowUtc: DateTime.utc(2026, 12, 13, 8, 1, 30),
      );

      expect(action, RuleRNetworkAction.none);
      expect(paused, 0, reason: '一次失败可能只是抖动，不许打扰用户');
      expect(await store.readNetworkFailStreak(), 1);
      expect(await store.readNetworkEvents(), isEmpty);
    });

    test('连续第 2 次失败 → 弹一次「暂停」并记 network_fail', () async {
      var paused = 0;
      final health = RuleRNetworkHealth(
        store: store,
        onPaused: (_) async => paused++,
      );

      await health.recordScan(down(), nowUtc: DateTime.utc(2026, 12, 13, 8, 1));
      final action = await health
          .recordScan(down(), nowUtc: DateTime.utc(2026, 12, 13, 8, 2));

      expect(action, RuleRNetworkAction.paused);
      expect(paused, 1);
      expect(await store.readNetworkFailStreak(), 2);

      final events = await store.readNetworkEvents();
      expect(events, hasLength(1));
      expect(events.single.type, RuleRNetworkEvent.typeFail);
      expect(events.single.consecutiveFailures, 2);
    });

    test('继续失败不再重复弹（去抖）', () async {
      var paused = 0;
      final health = RuleRNetworkHealth(
        store: store,
        onPaused: (_) async => paused++,
      );

      for (var i = 0; i < 5; i++) {
        await health.recordScan(
          down(),
          nowUtc: DateTime.utc(2026, 12, 13, 8, i),
        );
      }

      expect(paused, 1, reason: '5 次失败只弹 1 条');
      expect(await store.readNetworkFailStreak(), 5);
      final events = await store.readNetworkEvents();
      expect(events.where((e) => e.isFailure), hasLength(1));
    });

    test('恢复 → 弹「已恢复」并带上第一根被补扫的 bar', () async {
      var paused = 0;
      DateTime? resumedBar;
      final health = RuleRNetworkHealth(
        store: store,
        onPaused: (_) async => paused++,
        onResumed: (bar) async => resumedBar = bar,
      );

      await health.recordScan(down(), nowUtc: DateTime.utc(2026, 12, 13, 8, 1));
      await health.recordScan(down(), nowUtc: DateTime.utc(2026, 12, 13, 8, 2));
      expect(paused, 1);

      final backfilledBar = DateTime.utc(2026, 12, 13, 4);
      final action = await health.recordScan(
        healthy(bar: backfilledBar),
        nowUtc: DateTime.utc(2026, 12, 13, 8, 12),
      );

      expect(action, RuleRNetworkAction.resumed);
      expect(resumedBar, backfilledBar, reason: '要在通知里说清补扫的是哪一根');
      expect(await store.readNetworkFailStreak(), 0);

      final events = await store.readNetworkEvents();
      expect(events, hasLength(2));
      expect(events.last.type, RuleRNetworkEvent.typeOk);
      expect(events.last.barOpenTimeUtc, backfilledBar);
    });

    test('恢复后再次成功不重复弹', () async {
      var resumed = 0;
      final health = RuleRNetworkHealth(
        store: store,
        onResumed: (_) async => resumed++,
      );
      await health.recordScan(down(), nowUtc: DateTime.utc(2026, 12, 13, 8, 1));
      await health.recordScan(down(), nowUtc: DateTime.utc(2026, 12, 13, 8, 2));
      await health.recordScan(healthy(), nowUtc: DateTime.utc(2026, 12, 13, 8, 3));
      await health.recordScan(healthy(), nowUtc: DateTime.utc(2026, 12, 13, 8, 4));

      expect(resumed, 1);
    });

    test('跳过类结果（已扫过 / 剔除窗口）不影响网络状态', () async {
      var paused = 0;
      final health = RuleRNetworkHealth(
        store: store,
        onPaused: (_) async => paused++,
      );

      for (final phase in ['skip', 'skip-window']) {
        await health.recordScan(
          RuleRScanOutcome(phase: phase, requests: 0),
          nowUtc: DateTime.utc(2026, 12, 13, 8),
        );
      }

      expect(paused, 0);
      expect(await store.readNetworkFailStreak(), 0);
    });

    test('失败事件也可被单独记账（不进 observation 纸面记录）', () async {
      final health = RuleRNetworkHealth(store: store);
      await health.recordScan(down(), nowUtc: DateTime.utc(2026, 12, 13, 8, 1));
      await health.recordScan(down(), nowUtc: DateTime.utc(2026, 12, 13, 8, 2));

      // 网络事件在独立列表里，不污染观察记录的纸面记录
      expect(await store.readNetworkEvents(), hasLength(1));
      expect(await store.readPaperRecords(), isEmpty);
    });
  });

  group('扫描器：网络不可用时快速中止并保留队列', () {
    test('连续全失败 → networkDown=true、0 成功、队列保留（不丢合约）', () async {
      final source = DeadSource();
      await store.writeExchangeInfo(
        RuleRExchangeInfo(
          savedAtUtc: DateTime.utc(2026, 12, 13, 8, 1),
          filters: {
            for (var i = 0; i < 20; i++)
              'S$i USDT'.replaceAll(' ', ''): RuleRSymbolFilter(
                symbol: 'S$i USDT'.replaceAll(' ', ''),
                tickSize: '0.0001',
                pricePrecision: 4,
                tickSizeValue: 0.0001,
              ),
          },
        ),
      );

      final scanner = RuleRScanner(
        dataSource: source,
        store: store,
        notifier: SilentNotifier(),
        maxRequestsPerTick: 105,
        batchSize: 4,
        batchDelay: Duration.zero,
      );

      final outcome = await scanner.scanOnce(
        nowUtc: DateTime.utc(2026, 12, 13, 8, 1, 30),
      );

      expect(outcome.networkDown, isTrue);
      expect(outcome.requestsOk, 0);
      expect(outcome.requestsFailed,
          greaterThanOrEqualTo(RuleRScanner.networkFailureThreshold));
      expect(outcome.completed, isFalse, reason: '没扫完，不能推进 lastScannedBar');
      expect(outcome.pendingRemaining, 20, reason: '20 个合约全部还在队列里');
      expect(await store.readLastScannedBar(), isNull);
      expect(await store.readPendingQueue(), isNotNull);
      expect(source.klineCalls, lessThan(20),
          reason: '中止后不再把剩下 12 个也拖成超时');
    });
  });

  group('调度器：闹钟重复触发是幂等的', () {
    test('同一根 bar 被叫醒两次 → 第二次直接返回 null（不双份扫描）', () async {
      final source = DeadSource();
      await store.writeExchangeInfo(
        RuleRExchangeInfo(
          savedAtUtc: DateTime.utc(2026, 12, 13, 8, 1),
          filters: {
            'AAAUSDT': const RuleRSymbolFilter(
              symbol: 'AAAUSDT',
              tickSize: '0.0001',
              pricePrecision: 4,
              tickSizeValue: 0.0001,
            ),
          },
        ),
      );
      // 先手动标记「这根已扫过」，模拟闹钟和 App 内 tick 都到点
      await store.writeLastScannedBar(DateTime.utc(2026, 12, 13, 4));

      final runner = RuleRRunner(
        store: store,
        scanner: RuleRScanner(
          dataSource: source,
          store: store,
          notifier: SilentNotifier(),
          batchDelay: Duration.zero,
        ),
      );

      final now = DateTime.utc(2026, 12, 13, 8, 1, 30);
      final first = await runner.tick(now);
      // 第一次：没有 pending（这根已扫过）→ 直接不扫
      expect(first, isNull);
      expect(source.klineCalls, 0, reason: '已扫过的根不再发请求');

      final second = await runner.tick(now.add(const Duration(seconds: 5)));
      expect(second, isNull);
      expect(source.klineCalls, 0);
    });
  });
}
