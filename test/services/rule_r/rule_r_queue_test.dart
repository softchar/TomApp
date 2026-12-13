import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

import 'rule_r_fixtures.dart';

/// 假数据源：记录调用，按 symbol 返回预置 K 线。
class FakeSource implements RuleRDataSource {
  List<RuleRTicker> tickers = [];
  Map<String, RuleRSymbolFilter> filters = {};
  Map<String, List<RuleRBar>> klines = {};
  Set<String> failKlines = {};

  int tickerCalls = 0;
  final List<String> klineCalls = [];

  @override
  Future<List<RuleRTicker>> fetchTickers24h() async {
    tickerCalls++;
    return tickers;
  }

  @override
  Future<Map<String, RuleRSymbolFilter>> fetchExchangeInfo() async => filters;

  @override
  Future<List<RuleRBar>> fetch4hKlines(String symbol, {int limit = 182}) async {
    klineCalls.add(symbol);
    if (failKlines.contains(symbol)) throw Exception('klines down $symbol');
    return klines[symbol] ?? [];
  }
}

class FakeNotifier implements RuleRNotifier {
  final List<RuleRObservation> pushed = [];

  @override
  Future<void> push(RuleRObservation observation) async {
    pushed.add(observation);
  }
}

/// 待评队列（跨 tick 继续评估）回归测试。
///
/// 核心场景：冷启动宽松粗筛给出几十个候选、单 tick 预算只有几个 ——
/// 必须**一个都不丢**，包括排在预算之外、真正会触发的那个。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  late FakeSource source;
  late FakeNotifier notifier;
  late RuleRStore store;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    source = FakeSource();
    notifier = FakeNotifier();
    store = RuleRStore();
  });

  RuleRScanner buildScanner({int maxKlineRequests = 3}) => RuleRScanner(
        dataSource: source,
        store: store,
        notifier: notifier,
        maxKlineRequests: maxKlineRequests,
        batchSize: 4,
        batchDelay: Duration.zero,
      );

  /// 预置宇宙 + 上一根 bar 的 lastPrice 快照（粗筛基准）。
  Future<void> seedBaseline(Map<String, double> prices) async {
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

  /// 不触发的 K 线序列（4h 只涨 1%）。
  List<RuleRBar> flatSeries() => barSeries(
        tailBarOpenUtc: barOpen,
        eventClose: 108 * 1.01,
      )..add(formingBar(tailBarOpenUtc: barOpen, close: 109));

  /// 触发的 K 线序列。
  List<RuleRBar> triggeringSeries() => barSeries(tailBarOpenUtc: barOpen)
    ..add(formingBar(tailBarOpenUtc: barOpen, close: 122));

  test('排在预算之外的那一个真事件，后续 tick 会被评估并推送（不静默丢弃）', () async {
    // 6 个候选，estMove 从 12% 递减到 6.1%；预算 3 个/tick
    final prices = <String, double>{};
    final tickers = <RuleRTicker>[];
    for (var i = 0; i < 6; i++) {
      final symbol = 'C${i}USDT';
      prices[symbol] = 100;
      tickers.add(RuleRTicker(
        symbol: symbol,
        lastPrice: 112 - i.toDouble(), // 12%, 11%, ..., 7%
        lowPrice: 100,
        highPrice: 113,
      ));
    }
    await seedBaseline(prices);
    source.tickers = tickers;
    source.filters = {for (final s in prices.keys) s: filter(s)};
    source.klines = {
      for (final s in prices.keys) s: flatSeries(),
    };
    // 排序后 estMove 最低的那个（C5，7%）才是真事件
    source.klines['C5USDT'] = triggeringSeries();

    final scanner = buildScanner(maxKlineRequests: 3);

    // tick 1：只评了估算涨幅最高的 3 个，都没触发（真事件排在后面）
    final first = await scanner.scanOnce(nowUtc: now);
    expect(first.evaluated, 3);
    expect(first.pushed, 0, reason: '真事件不在第一批里');
    expect(first.pendingRemaining, 3);
    expect(first.completed, isFalse);
    expect(notifier.pushed, isEmpty);

    // tick 2：继续评剩下的 3 个 → 真事件被评估并推送
    final second = await scanner.scanOnce(nowUtc: now);
    expect(second.evaluated, 6, reason: '累计 6 个全部评估过');
    expect(second.completed, isTrue);
    expect(second.pendingRemaining, 0);
    expect(notifier.pushed, hasLength(1));
    expect(notifier.pushed.single.symbol, 'C5USDT',
        reason: '排在预算之外的真事件必须被推到');
    expect(source.klineCalls, contains('C5USDT'));

    // 每个候选只被拉过一次（没有重复评估）
    expect(source.klineCalls.length, source.klineCalls.toSet().length);
    expect(source.klineCalls.toSet().length, 6);
  });

  test('整个队列评完才推进 lastScannedBar（不会半根就走）', () async {
    final prices = {'AUSDT': 100.0, 'BUSDT': 100.0, 'CUSDT': 100.0, 'DUSDT': 100.0};
    await seedBaseline(prices);
    source.tickers = prices.keys
        .map((s) => RuleRTicker(
            symbol: s, lastPrice: 110, lowPrice: 100, highPrice: 112))
        .toList();
    source.klines = {for (final s in prices.keys) s: flatSeries()};

    final scanner = buildScanner(maxKlineRequests: 2);
    final first = await scanner.scanOnce(nowUtc: now);
    expect(first.completed, isFalse);
    expect(await store.readLastScannedBar(), isNull);
    expect(await store.readPendingQueue(), isNotNull);

    final second = await scanner.scanOnce(nowUtc: now);
    expect(second.completed, isTrue);
    expect(await store.readLastScannedBar(), barOpen);
    expect(await store.readPendingQueue(), isNull);
  });

  test('进程被杀后重启（新 scanner 实例）继续同一个队列', () async {
    final prices = {'AUSDT': 100.0, 'BUSDT': 100.0, 'CUSDT': 100.0};
    await seedBaseline(prices);
    source.tickers = prices.keys
        .map((s) => RuleRTicker(
            symbol: s, lastPrice: 110, lowPrice: 100, highPrice: 112))
        .toList();
    source.klines = {for (final s in prices.keys) s: flatSeries()};

    // 第一个实例只来得及评 1 个
    final sc1 = buildScanner(maxKlineRequests: 1);
    final first = await sc1.scanOnce(nowUtc: now);
    expect(first.evaluated, 1);
    expect(first.pendingRemaining, 2);

    // 模拟进程重启：新实例 + 同一份持久化
    final sc2 = buildScanner(maxKlineRequests: 1);
    var outcome = await sc2.scanOnce(nowUtc: now);
    expect(outcome.phase, 'continue', reason: '重启后接着队列走，不是重头扫');
    while (!outcome.completed) {
      outcome = await sc2.scanOnce(nowUtc: now);
    }
    expect(outcome.evaluated, 3, reason: '累计评估数跨重启保留');
    expect(source.klineCalls.toSet().length, 3);
  });

  test('跨到新根时放弃旧队列并打日志（不静默、不无限拖）', () async {
    // 手工塞一个「上一根」的队列
    await store.writePendingQueue(
      RuleRPendingQueue(
        barOpenTimeUtc: prevBarOpen,
        remaining: const [
          RuleRPendingCandidate(symbol: 'OLDUSDT', estMove: 0.09),
        ],
        totalCandidates: 1,
      ),
    );

    source.tickers = const [];
    await store.writeExchangeInfo(
      RuleRExchangeInfo(savedAtUtc: now, filters: {'AUSDT': filter('AUSDT')}),
    );

    final outcome = await buildScanner().scanOnce(nowUtc: now);

    expect(outcome.barOpenTimeUtc, barOpen, reason: '扫的是当前那根');
    expect(await store.readPendingQueue(), isNull, reason: '旧队列已清掉');
    expect(source.klineCalls, isEmpty, reason: '不会拿旧候选去评');
  });

  test('单候选临时失败会重排队，最多 3 次后才计 failed', () async {
    final prices = {'AUSDT': 100.0};
    await seedBaseline(prices);
    source.tickers = [
      const RuleRTicker(
          symbol: 'AUSDT', lastPrice: 110, lowPrice: 100, highPrice: 112),
    ];
    source.failKlines = {'AUSDT'};

    final scanner = buildScanner(maxKlineRequests: 3);

    final t1 = await scanner.scanOnce(nowUtc: now);
    expect(t1.completed, isFalse);
    expect(t1.pendingRemaining, 1, reason: '失败后重新入队，不是丢掉');

    final t2 = await scanner.scanOnce(nowUtc: now);
    expect(t2.completed, isFalse);
    expect(t2.pendingRemaining, 1);

    final t3 = await scanner.scanOnce(nowUtc: now);
    expect(t3.completed, isTrue, reason: '试满 3 次后放弃这个候选并收工');
    expect(t3.failed, 1);
    expect(t3.evaluated, 0);
    expect(source.klineCalls.where((s) => s == 'AUSDT').length, 3);
  });

  test('队列不会因为候选多而丢：60 个候选逐个评完', () async {
    final prices = <String, double>{};
    final tickers = <RuleRTicker>[];
    for (var i = 0; i < 60; i++) {
      final symbol = 'M${i.toString().padLeft(2, '0')}USDT';
      prices[symbol] = 100;
      tickers.add(RuleRTicker(
          symbol: symbol, lastPrice: 110, lowPrice: 100, highPrice: 112));
    }
    await seedBaseline(prices);
    source.tickers = tickers;
    source.klines = {for (final s in prices.keys) s: flatSeries()};

    final scanner = buildScanner(maxKlineRequests: 17);
    var outcome = await scanner.scanOnce(nowUtc: now);
    expect(outcome.candidates, 60);
    expect(outcome.pendingRemaining, 43);

    var ticks = 1;
    while (!outcome.completed && ticks < 20) {
      outcome = await scanner.scanOnce(nowUtc: now);
      ticks++;
    }
    expect(outcome.completed, isTrue);
    expect(outcome.evaluated, 60);
    expect(outcome.pendingRemaining, 0);
    expect(source.klineCalls.toSet().length, 60);
    expect(ticks, lessThanOrEqualTo(4), reason: '17/tick → 4 个 tick 内评完');
  });
}
