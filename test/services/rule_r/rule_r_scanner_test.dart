import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_runner.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

import 'rule_r_fixtures.dart';

/// 假数据源：记录调用次数，按 symbol 返回预置 K 线。
class FakeRuleRSource implements RuleRDataSource {
  List<RuleRTicker> tickers = [];
  Map<String, RuleRSymbolFilter> filters = {};
  Map<String, List<RuleRBar>> klines = {};
  Set<String> failKlines = {};
  bool failTickers = false;
  bool failExchangeInfo = false;

  int tickerCalls = 0;
  int exchangeInfoCalls = 0;
  final List<String> klineCalls = [];

  @override
  Future<List<RuleRTicker>> fetchTickers24h() async {
    tickerCalls++;
    if (failTickers) throw Exception('ticker down');
    return tickers;
  }

  @override
  Future<Map<String, RuleRSymbolFilter>> fetchExchangeInfo() async {
    exchangeInfoCalls++;
    if (failExchangeInfo) throw Exception('exchangeInfo down');
    return filters;
  }

  @override
  Future<List<RuleRBar>> fetch4hKlines(String symbol, {int limit = 182}) async {
    klineCalls.add(symbol);
    if (failKlines.contains(symbol)) throw Exception('klines down $symbol');
    return klines[symbol] ?? [];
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

  RuleRScanner buildScanner({int maxKlineRequests = 17}) => RuleRScanner(
        dataSource: source,
        store: store,
        notifier: notifier,
        maxKlineRequests: maxKlineRequests,
        batchSize: 4,
        batchDelay: Duration.zero,
      );

  /// 预置「上一根 4h 根」的快照（粗筛基准）与宇宙。
  Future<void> seedBaseline({
    Map<String, double> prices = const {
      'AAAUSDT': 100,
      'BBBUSDT': 100,
      'CCCUSDT': 100,
    },
  }) async {
    await store.writeSnapshot(
      RuleRSnapshot(barOpenTimeUtc: prevBarOpen, prices: prices),
    );
    await store.writeExchangeInfo(
      RuleRExchangeInfo(
        savedAtUtc: now,
        filters: {for (final s in prices.keys) s: filter(s)},
      ),
    );
  }

  group('RuleRScanner', () {
    test('正常扫描：只对粗筛通过的合约拉 klines，触发即推送 + 落纸面记录', () async {
      await seedBaseline();
      await store.writeCooldown('CCCUSDT', now.subtract(const Duration(hours: 1)));

      source.tickers = [
        // AAA: 相对上一根 +12% → 过粗筛，且 K 线满足规则 R
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
        // BBB: 相对上一根 +2% → 粗筛就被挡掉（不许浪费请求）
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 102, lowPrice: 100, highPrice: 103),
        // CCC: +9% 但 1 小时前刚推过 → 冷却，不许浪费请求
        const RuleRTicker(
            symbol: 'CCCUSDT', lastPrice: 109, lowPrice: 100, highPrice: 110),
      ];
      final bars = barSeries(tailBarOpenUtc: barOpen)
        ..add(formingBar(tailBarOpenUtc: barOpen, close: 122));
      source.klines = {'AAAUSDT': bars, 'BBBUSDT': bars, 'CCCUSDT': bars};

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.completed, isTrue);
      expect(outcome.candidates, 1,
          reason: 'CCC 在 24h 冷却里，不进队列；候选 = 入队数');
      expect(source.klineCalls, ['AAAUSDT'], reason: '只对候选拉 K 线');
      expect(outcome.evaluated, 1);
      expect(outcome.triggered, 1);
      expect(outcome.pushed, 1);
      expect(outcome.requests, 2, reason: 'ticker 1 次 + klines 1 次');
      expect(outcome.usedFallbackPrefilter, isFalse);

      expect(notifier.pushed, hasLength(1));
      final pushed = notifier.pushed.single;
      expect(pushed.symbol, 'AAAUSDT');
      expect(pushed.entry, closeTo(121.9, 1e-9));
      expect(pushed.stop, closeTo(121.9 * 0.83, 1e-9));
      expect(pushed.target, closeTo(121.9 * 1.11, 1e-9));

      // 纸面记录已落盘
      final records = await store.readPaperRecords();
      expect(records, hasLength(1));
      expect(records.single.symbol, 'AAAUSDT');

      // 冷却已写入，lastScannedBar 已推进
      final cooldowns = await store.readCooldowns();
      expect(cooldowns.containsKey('AAAUSDT'), isTrue);
      expect(await store.readLastScannedBar(), barOpen);

      // 快照已按「本次刚收盘的这根」落盘，供下一根粗筛
      final snap = await store.readSnapshot();
      expect(snap!.barOpenTimeUtc, barOpen);
      expect(snap.prices['AAAUSDT'], closeTo(112, 1e-9));
    });

    test('同一根只扫一次：第二次调用直接跳过，不发请求', () async {
      await seedBaseline();
      source.tickers = [
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 101, lowPrice: 100, highPrice: 102),
      ];

      final scanner = buildScanner();
      final first = await scanner.scanOnce(nowUtc: now);
      expect(first.completed, isTrue);

      final callsAfterFirst = source.tickerCalls + source.exchangeInfoCalls;
      final second = await scanner.scanOnce(nowUtc: now);
      expect(second.completed, isFalse);
      expect(second.skipReason, '该 4h 根已扫描过');
      expect(source.tickerCalls + source.exchangeInfoCalls, callsAfterFirst);
    });

    test('请求预算：单 tick 不超过 maxKlineRequests 次 klines，其余进队列（不丢）', () async {
      final prices = <String, double>{};
      for (var i = 0; i < 30; i++) {
        prices['S${i}USDT'] = 100;
      }
      await seedBaseline(prices: prices);
      source.tickers = prices.keys
          .map((s) => RuleRTicker(
              symbol: s, lastPrice: 112, lowPrice: 100, highPrice: 113))
          .toList();
      final bars = barSeries(tailBarOpenUtc: barOpen)
        ..add(formingBar(tailBarOpenUtc: barOpen, close: 122));
      source.klines = {for (final s in prices.keys) s: bars};

      final scanner = buildScanner(maxKlineRequests: 4);
      final first = await scanner.scanOnce(nowUtc: now);

      expect(first.candidates, 30);
      expect(source.klineCalls, hasLength(4), reason: '单个 tick 最多评 4 个');
      expect(first.evaluated, 4);
      expect(first.pendingRemaining, 26, reason: '剩下的 26 个进了待评队列');
      expect(first.queued, 26);
      expect(first.completed, isFalse);
      // ticker 1 + klines 4 = 5，仍 < 20
      expect(first.requests, 5);
      expect(first.requests, lessThan(20));
      expect(await store.readLastScannedBar(), isNull,
          reason: '本根没评完就不推进 lastScannedBar');

      // 后续 tick 继续，直到把这 30 个全部评完
      var outcome = first;
      var ticks = 1;
      while (!outcome.completed && ticks < 10) {
        outcome = await scanner.scanOnce(nowUtc: now);
        ticks++;
      }

      expect(outcome.completed, isTrue, reason: '队列必须被清空');
      expect(outcome.evaluated, 30, reason: '30 个候选全部评估过');
      expect(outcome.pendingRemaining, 0);
      expect(outcome.failed, 0);
      expect(source.klineCalls.toSet().length, 30,
          reason: '每个候选恰好被拉过一次 klines（无重复、无遗漏）');
      expect(source.klineCalls, hasLength(30));
      expect(await store.readLastScannedBar(), barOpen);
      expect(await store.readPendingQueue(), isNull, reason: '队列已清空落盘');
    });

    test('单合约临时失败：不影响其它合约，且失败的那个会重新入队（不丢）', () async {
      await seedBaseline();
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 111, lowPrice: 100, highPrice: 112),
      ];
      final bars = barSeries(tailBarOpenUtc: barOpen)
        ..add(formingBar(tailBarOpenUtc: barOpen, close: 122));
      source.failKlines = {'AAAUSDT'};
      source.klines = {'BBBUSDT': bars};

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.evaluated, 1);
      expect(outcome.pushed, 1);
      expect(notifier.pushed.single.symbol, 'BBBUSDT');
      expect(outcome.failed, 0, reason: '第一次失败不算 failed');
      expect(outcome.pendingRemaining, 1, reason: 'AAAUSDT 重新入队等下一 tick');
      expect(outcome.completed, isFalse);
    });

    test('候选全部失败（网络断）：不推进 lastScannedBar，等下一次补扫', () async {
      await seedBaseline();
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
      ];
      source.failKlines = {'AAAUSDT'};

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.completed, isFalse);
      expect(outcome.evaluated, 0);
      expect(await store.readLastScannedBar(), isNull, reason: '必须能重试');
    });

    test('ticker 不可用：整体跳过且不推进 lastScannedBar', () async {
      await seedBaseline();
      source.failTickers = true;

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.completed, isFalse);
      expect(outcome.skipReason, 'ticker/24hr 不可用');
      expect(await store.readLastScannedBar(), isNull);
    });

    test('exchangeInfo 未缓存时只多打 1 次请求（每天一次）', () async {
      // 不 seed exchangeInfo，只 seed 快照
      await store.writeSnapshot(
        RuleRSnapshot(barOpenTimeUtc: prevBarOpen, prices: {'AAAUSDT': 100}),
      );
      source.filters = {'AAAUSDT': filter('AAAUSDT')};
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 101, lowPrice: 100, highPrice: 102),
      ];

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(source.exchangeInfoCalls, 1);
      expect(outcome.requests, 2, reason: 'exchangeInfo 1 + ticker 1');
      expect(outcome.completed, isTrue);
    });

    test('快照缺失（冷启动）：退化为 24h 低点宽松超集，不漏但候选更多', () async {
      // 只 seed exchangeInfo，不 seed 快照
      await store.writeExchangeInfo(
        RuleRExchangeInfo(
          savedAtUtc: now,
          filters: {
            'AAAUSDT': filter('AAAUSDT'),
            'BBBUSDT': filter('BBBUSDT'),
          },
        ),
      );
      source.tickers = [
        // 24h 振幅 15%，当前价高于低点 10% → 宽松必要条件成立
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 110, lowPrice: 100, highPrice: 115),
        // 24h 振幅只有 3% → 不可能 4h 涨 8%，被必要条件挡掉
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 101, lowPrice: 100, highPrice: 103),
      ];
      final bars = barSeries(tailBarOpenUtc: barOpen)
        ..add(formingBar(tailBarOpenUtc: barOpen, close: 122));
      source.klines = {'AAAUSDT': bars};

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.usedFallbackPrefilter, isTrue);
      expect(outcome.candidates, 1);
      expect(source.klineCalls, ['AAAUSDT']);
      expect(outcome.pushed, 1);
    });

    test('推送失败：不写冷却、不落纸面记录（下次还能再试）', () async {
      await seedBaseline();
      source.tickers = [
        const RuleRTicker(
            symbol: 'AAAUSDT', lastPrice: 112, lowPrice: 100, highPrice: 113),
      ];
      final bars = barSeries(tailBarOpenUtc: barOpen)
        ..add(formingBar(tailBarOpenUtc: barOpen, close: 122));
      source.klines = {'AAAUSDT': bars};
      notifier.fail = true;

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.triggered, 1);
      expect(outcome.pushed, 0);
      expect(await store.readPaperRecords(), isEmpty);
      expect((await store.readCooldowns()).containsKey('AAAUSDT'), isFalse);
    });

    test('非宇宙合约（如非 USDT 永续）不参与', () async {
      await seedBaseline();
      source.tickers = [
        const RuleRTicker(
            symbol: 'BTCUSDT_261225', lastPrice: 500, lowPrice: 100,
            highPrice: 600),
      ];

      final outcome = await buildScanner().scanOnce(nowUtc: now);

      expect(outcome.candidates, 0);
      expect(source.klineCalls, isEmpty);
    });

    test('Runner.tick：不到收盘后 90s 不扫；到点扫一次；同一根不重复扫', () async {
      await seedBaseline();
      source.tickers = [
        const RuleRTicker(
            symbol: 'BBBUSDT', lastPrice: 101, lowPrice: 100, highPrice: 102),
      ];

      final runner = RuleRRunner(store: store, scanner: buildScanner());

      // 收盘后 5s：不扫
      expect(await runner.tick(barClose.add(const Duration(seconds: 5))), isNull);
      expect(source.tickerCalls, 0);

      // 收盘后 90s：扫
      final first = await runner.tick(now);
      expect(first, isNotNull);
      expect(first!.completed, isTrue);
      expect(source.tickerCalls, 1);

      // 30 分钟后同一根：不再扫（内存缓存 + 持久化双保险）
      expect(
        await runner.tick(barClose.add(const Duration(minutes: 30))),
        isNull,
      );
      expect(source.tickerCalls, 1);
    });
  });
}
