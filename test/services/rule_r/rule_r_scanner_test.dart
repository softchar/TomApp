import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_runner.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

import 'rule_r_fixtures.dart';

/// 假数据源：记录每次调用（含 limit），按 symbol 返回预置 K 线。
///
/// 与真实 fapi 行为一致：`limit=3` 只返回**最后 3 根**（通常是
/// `[上一根, 事件根, 正在走的根]`），`limit=182` 返回整段历史。
class FakeRuleRSource implements RuleRDataSource {
  List<RuleRTicker> tickers = [];
  Map<String, RuleRSymbolFilter> filters = {};
  Map<String, List<RuleRBar>> klines = {};
  List<RuleRBar> defaultKlines = const [];
  Set<String> failKlines = {};

  /// 只在第二道（limit=182）失败，第一道正常 —— 用于验证候选重排队。
  Set<String> failStageBOnly = {};
  bool failTickers = false;

  int tickerCalls = 0;
  int exchangeInfoCalls = 0;
  final List<String> klineCalls = [];
  final List<int> klineLimits = [];

  /// 第一道（limit=3）调用过的合约。
  List<String> get stageACalls => [
        for (var i = 0; i < klineCalls.length; i++)
          if (klineLimits[i] == RuleRScanner.stageAKlinesLimit) klineCalls[i],
      ];

  /// 第二道（limit=182）调用过的候选。
  List<String> get stageBCalls => [
        for (var i = 0; i < klineCalls.length; i++)
          if (klineLimits[i] == RuleRScanner.stageBKlinesLimit) klineCalls[i],
      ];

  @override
  Future<List<RuleRTicker>> fetchTickers24h() async {
    tickerCalls++;
    if (failTickers) throw Exception('ticker down');
    return tickers;
  }

  @override
  Future<Map<String, RuleRSymbolFilter>> fetchExchangeInfo() async {
    exchangeInfoCalls++;
    return filters;
  }

  @override
  Future<List<RuleRBar>> fetch4hKlines(String symbol, {int limit = 182}) async {
    klineCalls.add(symbol);
    klineLimits.add(limit);
    if (failKlines.contains(symbol)) throw Exception('klines down $symbol');
    if (limit > RuleRScanner.stageAKlinesLimit &&
        failStageBOnly.contains(symbol)) {
      throw Exception('stageB down $symbol');
    }
    final full = klines[symbol] ?? defaultKlines;
    if (full.length <= limit) return List<RuleRBar>.of(full);
    return full.sublist(full.length - limit);
  }
}

/// 记录推送的假通知器。
class FakeNotifier implements RuleRNotifier {
  final List<RuleRObservation> pushed = [];
  bool fail = false;

  @override
  Future<void> push(RuleRObservation observation) async {
    if (fail) throw Exception('push failed');
    pushed.add(observation);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 事件根 2026-11-22 08:00–12:00 UTC；扫描时刻 = 收盘后 90s
  final barOpen = DateTime.utc(2026, 11, 22, 8);
  final barClose = DateTime.utc(2026, 11, 22, 12);
  final now = barClose.add(const Duration(seconds: 90));
  final prevBarOpen = barOpen.subtract(const Duration(hours: 4));

  RuleRSymbolFilter filter(String s) => RuleRSymbolFilter(
        symbol: s,
        tickSize: '0.0001',
        pricePrecision: 4,
        tickSizeValue: 0.0001,
      );

  late FakeRuleRSource source;
  late FakeNotifier notifier;
  late RuleRStore store;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    source = FakeRuleRSource();
    notifier = FakeNotifier();
    store = RuleRStore();
  });

  RuleRScanner buildScanner({
    int maxRequestsPerTick = 105,
    int stageBReservedRequests = 12,
  }) =>
      RuleRScanner(
        dataSource: source,
        store: store,
        notifier: notifier,
        maxRequestsPerTick: maxRequestsPerTick,
        stageBReservedRequests: stageBReservedRequests,
        batchSize: 4,
        batchDelay: Duration.zero,
      );

  /// 触发规则 R 的 K 线：move +12.87%、vr 6、prior20 +8%、liq 0.62 亿。
  List<RuleRBar> triggerSeries() => barSeries(tailBarOpenUtc: barOpen)
    ..add(formingBar(tailBarOpenUtc: barOpen, close: 122));

  /// 不触发的 K 线：事件根只涨 +1%（第一道就会被挡掉）。
  List<RuleRBar> flatSeries() => barSeries(
        tailBarOpenUtc: barOpen,
        prevClose: 100,
        eventClose: 101,
        anchorClose: 100,
      )..add(formingBar(tailBarOpenUtc: barOpen, close: 101));

  /// 预置宇宙（exchangeInfo）+ 可选快照。
  Future<void> seedUniverse(
    List<String> symbols, {
    Map<String, double>? snapshotPrices,
    DateTime? snapshotCapturedAt,
  }) async {
    await store.writeExchangeInfo(
      RuleRExchangeInfo(
        savedAtUtc: now,
        filters: {for (final s in symbols) s: filter(s)},
      ),
    );
    if (snapshotPrices != null) {
      await store.writeSnapshot(RuleRSnapshot(
        barOpenTimeUtc: prevBarOpen,
        prices: snapshotPrices,
        capturedAtUtc: snapshotCapturedAt,
      ));
    }
  }

  group('RuleRScanner 两阶段', () {
    test('正常扫描：第一道用真实收盘价筛，第二道才对候选拉 182 根', () async {
      await seedUniverse(['AAAUSDT', 'BBBUSDT', 'CCCUSDT']);
      await store.writeCooldown('CCCUSDT', now.subtract(const Duration(hours: 1)));

      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 102, lowPrice: 100, highPrice: 103),
        const RuleRTicker(
            symbol: 'CCCUSDT', lastPrice: 109, lowPrice: 100, highPrice: 110),
      ];
      source.klines = {
        'AAAUSDT': triggerSeries(),
        'BBBUSDT': flatSeries(),
      };

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.completed, isTrue);
      expect(outcome.symbolsTotal, 2,
          reason: 'CCC 在 24h 冷却内，建队列时就剔掉（这条排除是可证明安全的）');
      expect(outcome.symbolsChecked, 2);
      expect(source.stageACalls.toSet(), {'AAAUSDT', 'BBBUSDT'},
          reason: '第一道把宇宙里每个合约都过一遍');
      expect(source.stageACalls, hasLength(2));
      expect(source.stageBCalls, ['AAAUSDT'],
          reason: '只有真实 move ≥8% 的候选才拉 182 根');
      expect(outcome.candidates, 1);
      expect(outcome.evaluated, 1);
      expect(outcome.triggered, 1);
      expect(outcome.pushed, 1);
      expect(outcome.requests, 4, reason: 'ticker 1 + 第一道 2 + 第二道 1');

      expect(notifier.pushed, hasLength(1));
      final pushed = notifier.pushed.single;
      expect(pushed.symbol, 'AAAUSDT');
      expect(pushed.entry, closeTo(121.9, 1e-9));
      expect(pushed.stop, closeTo(121.9 * 0.83, 1e-9));
      expect(pushed.target, closeTo(121.9 * 1.11, 1e-9));

      expect(await store.readPaperRecords(), hasLength(1));
      expect((await store.readCooldowns()).containsKey('AAAUSDT'), isTrue);
      expect(await store.readLastScannedBar(), barOpen);

      // 快照已按「本次刚收盘的这根」+ 采集时刻落盘
      final snap = await store.readSnapshot();
      expect(snap!.barOpenTimeUtc, barOpen);
      expect(snap.capturedAtUtc, now);
      expect(snap.prices['AAAUSDT'], closeTo(112, 1e-9));
    });

    // ── 真机假阴性的复现与回归 ──────────────────────────────
    test('回归（真机 2026-12-13 假阴性）：快照取自 bar 中间时刻时，真事件仍必须命中',
        () async {
      await seedUniverse(
        ['TNSRUSDT'],
        // 补扫时（收盘前 1h20m）落下的快照：那时价格已经从 100 涨到 110
        snapshotPrices: {'TNSRUSDT': 110},
        // 上一根收盘 04:00Z，快照采集于 02:39Z → 距收盘 −4860s（非边界快照）
        snapshotCapturedAt: barOpen.subtract(const Duration(seconds: 4860)),
      );
      // 扫描时刻故意晚 20 分钟（04:20Z）。事件根本身 +12.87%（108 → 121.9），
      // 但收盘后价格已回撤到 110.5。
      final lateNow = barClose.add(const Duration(minutes: 20));
      source.tickers = [
        const RuleRTicker(
            symbol: 'TNSRUSDT', lastPrice: 110.5, lowPrice: 100, highPrice: 123),
      ];
      // 事件根 K 线：上一根收盘 108、事件根收盘 121.9（+12.87%）
      source.klines = {'TNSRUSDT': triggerSeries()};

      // 旧逻辑的估算值：live / 中间时刻快照 − 1 = 110.5/110 − 1 ≈ +0.45%
      // < 6% 的粗筛门槛 → 旧实现会把这条真事件过滤掉（这就是那个假阴性）。
      const oldEstimate = 110.5 / 110 - 1;
      expect(oldEstimate * 100, lessThan(6.0),
          reason: '证明确实复现了旧路径会漏掉的条件');

      final outcome = await buildScanner().scanOnce(nowUtc: lateNow);

      expect(outcome.snapshotAgeSeconds, lessThan(0),
          reason: '快照采于收盘前 → 负数，明确不是边界快照');
      expect(outcome.snapshotIsBoundary, isFalse);
      expect(outcome.symbolsChecked, 1);
      expect(outcome.candidates, 1, reason: '第一道用真实收盘价算，12.87% ≥ 8%');
      expect(outcome.pushed, 1, reason: '旧逻辑漏掉的事件，新逻辑必须推送');
      expect(notifier.pushed.single.symbol, 'TNSRUSDT');
      expect(notifier.pushed.single.movePct, closeTo(12.87, 0.01));
    });

    test('边界快照（收盘后 90s 采集）会被标记出来', () async {
      await seedUniverse(
        ['AAAUSDT'],
        snapshotPrices: {'AAAUSDT': 108},
        snapshotCapturedAt: barOpen.add(const Duration(seconds: 90)),
      );
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
      ];
      source.klines = {'AAAUSDT': triggerSeries()};

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.snapshotAgeSeconds, 90);
      expect(outcome.snapshotIsBoundary, isTrue);
      expect(outcome.pushed, 1);
    });

    test('排序提示低（无 ticker / 无快照）的合约照样会被检查，不会被排除', () async {
      await seedUniverse(['AAAUSDT', 'ZZZUSDT']);
      // 只给 ZZZ 一个 ticker，AAA 没有 → AAA 的 sortHint = 0（排在最后）
      source.tickers = [
        const RuleRTicker(
            symbol: 'ZZZUSDT', lastPrice: 101, lowPrice: 100, highPrice: 102),
      ];
      source.klines = {
        'AAAUSDT': triggerSeries(),
        'ZZZUSDT': flatSeries(),
      };

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.symbolsChecked, 2, reason: '没有排序提示也照样检查');
      expect(source.stageACalls.toSet(), {'AAAUSDT', 'ZZZUSDT'});
      expect(notifier.pushed.single.symbol, 'AAAUSDT',
          reason: '排序靠后不影响结果');
    });

    test('第一道只用已收盘那根：未收盘根（价格翻倍）不能参与', () async {
      await seedUniverse(['AAAUSDT']);
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 200, lowPrice: 100, highPrice: 200),
      ];
      // 已收盘序列 move 只有 +1%；未收盘根涨到 200（若被算进来会误判成 +85%）
      source.klines = {
        'AAAUSDT': barSeries(
          tailBarOpenUtc: barOpen,
          prevClose: 100,
          eventClose: 101,
          anchorClose: 100,
        )
          ..add(formingBar(tailBarOpenUtc: barOpen, close: 200)),
      };

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.symbolsChecked, 1);
      expect(outcome.candidates, 0, reason: '未收盘根不参与 move');
      expect(source.stageBCalls, isEmpty);
      expect(notifier.pushed, isEmpty);
    });

    test('同一根只扫一次：第二次调用直接跳过，不发请求', () async {
      await seedUniverse(['BBBUSDT']);
      source.tickers = [
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 101, lowPrice: 100, highPrice: 102),
      ];
      source.klines = {'BBBUSDT': flatSeries()};

      final scanner = buildScanner();
      final first = await scanner.scanOnce(nowUtc: now);
      expect(first.completed, isTrue);

      final callsAfterFirst =
          source.tickerCalls + source.exchangeInfoCalls + source.klineCalls.length;
      final second = await scanner.scanOnce(nowUtc: now);
      expect(second.completed, isFalse);
      expect(second.skipReason, '该 4h 根已扫描过');
      expect(
        source.tickerCalls + source.exchangeInfoCalls + source.klineCalls.length,
        callsAfterFirst,
      );
    });

    test('请求预算：单 tick 不超过 maxRequestsPerTick，剩下的跨 tick 做完', () async {
      final symbols = [for (var i = 0; i < 30; i++) 'S${i}USDT'];
      await seedUniverse(symbols);
      source.tickers = [
        for (final s in symbols)
          RuleRTicker(symbol: s, lastPrice: 112, lowPrice: 100, highPrice: 113),
      ];
      source.klines = {for (final s in symbols) s: flatSeries()};

      final scanner = buildScanner(
        maxRequestsPerTick: 20,
        stageBReservedRequests: 4,
      );
      final first = await scanner.scanOnce(nowUtc: now);

      expect(first.requests, lessThanOrEqualTo(20));
      expect(first.symbolsChecked, 19,
          reason: 'ticker 1 + 第一道 19 = 20 请求（预算算的是全部请求）');
      expect(first.completed, isFalse);
      expect(await store.readLastScannedBar(), isNull,
          reason: '没检查完就不推进 lastScannedBar');
      expect(await store.readPendingQueue(), isNotNull);

      var outcome = first;
      var ticks = 1;
      while (!outcome.completed && ticks < 20) {
        outcome = await scanner.scanOnce(nowUtc: now);
        ticks++;
        expect(outcome.requests, lessThanOrEqualTo(20),
            reason: '每个 tick 都不许超预算');
      }

      expect(outcome.completed, isTrue);
      expect(outcome.symbolsChecked, 30, reason: '30 个合约全部检查过');
      expect(outcome.pendingRemaining, 0);
      expect(source.stageACalls.toSet().length, 30);
      expect(await store.readLastScannedBar(), barOpen);
      expect(await store.readPendingQueue(), isNull);
    });

    test('第一道取数失败：留在队列重试，3 次后才计入 symbolsFailed', () async {
      await seedUniverse(['AAAUSDT', 'BBBUSDT']);
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
      ];
      source.failKlines = {'AAAUSDT'};
      source.klines = {'BBBUSDT': triggerSeries()};

      final scanner = buildScanner();
      var outcome = await scanner.scanOnce(nowUtc: now);

      // 第一次失败：AAA 留在队列里（不静默丢），BBB 已经推出
      expect(outcome.completed, isFalse);
      expect(outcome.symbolsFailed, 0);
      expect(outcome.pushed, 1);
      expect(notifier.pushed.single.symbol, 'BBBUSDT');

      var ticks = 1;
      while (!outcome.completed && ticks < 6) {
        outcome = await scanner.scanOnce(nowUtc: now);
        ticks++;
      }
      expect(outcome.completed, isTrue);
      expect(outcome.symbolsFailed, 1, reason: '3 次都失败才计 failed');
      expect(outcome.symbolsChecked, 1, reason: 'BBB 检查成功、AAA 从未成功');
      final aaaCalls = source.stageACalls.where((s) => s == 'AAAUSDT').length;
      expect(aaaCalls, RuleRScanner.maxAttempts);
    });

    test('第二道失败：候选重新入队，3 次后才计入 failed', () async {
      await seedUniverse(['AAAUSDT']);
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
      ];
      source.klines = {'AAAUSDT': triggerSeries()};
      // 第一道（limit=3）正常，第二道（limit=182）一直失败
      source.failStageBOnly = {'AAAUSDT'};

      final scanner = buildScanner();
      var outcome = await scanner.scanOnce(nowUtc: now);
      expect(outcome.candidates, 1);
      expect(outcome.failed, 0, reason: '第一次失败会重新入队');
      expect(outcome.completed, isFalse);

      var ticks = 1;
      while (!outcome.completed && ticks < 6) {
        outcome = await scanner.scanOnce(nowUtc: now);
        ticks++;
      }
      expect(outcome.completed, isTrue);
      expect(outcome.failed, 1);
      expect(outcome.evaluated, 0);
      expect(notifier.pushed, isEmpty);
      expect(source.stageBCalls.where((s) => s == 'AAAUSDT').length,
          RuleRScanner.maxAttempts);
    });

    test('ticker 不可用不再是致命错误：照样评估全宇宙，只是排序退化', () async {
      await seedUniverse(['AAAUSDT', 'BBBUSDT']);
      source.failTickers = true;
      source.klines = {
        'AAAUSDT': triggerSeries(),
        'BBBUSDT': flatSeries(),
      };

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.completed, isTrue);
      expect(outcome.symbolsChecked, 2);
      expect(outcome.pushed, 1, reason: 'ticker 只用于排序，缺了也要能命中');
      expect(await store.readLastScannedBar(), barOpen);
    });

    test('exchangeInfo 未缓存时只多打 1 次请求（每天一次）', () async {
      source.filters = {'AAAUSDT': filter('AAAUSDT')};
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 101, lowPrice: 100, highPrice: 102),
      ];
      source.klines = {'AAAUSDT': flatSeries()};

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(source.exchangeInfoCalls, 1);
      expect(outcome.requests, 3,
          reason: 'exchangeInfo 1 + ticker 1 + 第一道 1');
      expect(outcome.completed, isTrue);
    });

    test('推送失败：不写冷却、不落纸面记录（下次还能再试）', () async {
      await seedUniverse(['AAAUSDT']);
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
      ];
      source.klines = {'AAAUSDT': triggerSeries()};
      notifier.fail = true;

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.triggered, 1);
      expect(outcome.pushed, 0);
      expect(await store.readPaperRecords(), isEmpty);
      expect((await store.readCooldowns()).containsKey('AAAUSDT'), isFalse);
    });

    test('非宇宙合约（不在 exchangeInfo 里）不参与，不发 klines 请求', () async {
      await seedUniverse(['AAAUSDT']);
      source.tickers = [
        const RuleRTicker(
            symbol: 'BTCUSDT_261225',
            lastPrice: 500,
            lowPrice: 100,
            highPrice: 600),
      ];
      source.klines = {'AAAUSDT': flatSeries()};

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.candidates, 0);
      expect(source.stageACalls, ['AAAUSDT'],
          reason: '只检查宇宙内合约');
      expect(source.klineCalls, isNot(contains('BTCUSDT_261225')));
    });

    test('剔除窗口（16:00Z 那根）：不评估、不请求、也不算漏扫', () async {
      final windowBar = DateTime.utc(2026, 11, 22, 16);
      final windowNow = windowBar
          .add(RuleRTime.barDuration)
          .add(const Duration(seconds: 90));
      await seedUniverse(['AAAUSDT']);
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
      ];
      source.klines = {'AAAUSDT': triggerSeries()};

      final outcome = await buildScanner().scanOnce(nowUtc: windowNow);

      expect(outcome.completed, isTrue);
      expect(outcome.phase, 'skip-window');
      expect(source.klineCalls, isEmpty);
      expect(source.tickerCalls, 0);
      expect(notifier.pushed, isEmpty);
      expect(await store.readLastScannedBar(), windowBar);
    });

    test('Runner.tick：不到收盘后 90s 不扫；到点扫一次；同一根不重复扫', () async {
      await seedUniverse(['BBBUSDT']);
      source.tickers = [
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 101, lowPrice: 100, highPrice: 102),
      ];
      source.klines = {'BBBUSDT': flatSeries()};

      final runner = RuleRRunner(store: store, scanner: buildScanner());

      expect(await runner.tick(barClose.add(const Duration(seconds: 5))), isNull);
      expect(source.tickerCalls, 0);

      final first = await runner.tick(now);
      expect(first, isNotNull);
      expect(first!.completed, isTrue);
      expect(source.tickerCalls, 1);

      expect(
        await runner.tick(barClose.add(const Duration(minutes: 30))),
        isNull,
      );
      expect(source.tickerCalls, 1);
    });
  });
}
