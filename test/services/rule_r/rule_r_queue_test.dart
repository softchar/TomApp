import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_data_source.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';
import 'package:tomapp/services/rule_r/rule_r_scanner.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

import 'rule_r_fixtures.dart';

/// 假数据源：`limit=3` 返回尾部 3 根，`limit=182` 返回整段（与 fapi 一致）。
class FakeSource implements RuleRDataSource {
  List<RuleRTicker> tickers = [];
  Map<String, RuleRSymbolFilter> filters = {};
  Map<String, List<RuleRBar>> klines = {};
  Set<String> failKlines = {};

  final List<String> klineCalls = [];
  final List<int> klineLimits = [];

  List<String> get stageACalls => [
        for (var i = 0; i < klineCalls.length; i++)
          if (klineLimits[i] == RuleRScanner.stageAKlinesLimit) klineCalls[i],
      ];
  List<String> get stageBCalls => [
        for (var i = 0; i < klineCalls.length; i++)
          if (klineLimits[i] == RuleRScanner.stageBKlinesLimit) klineCalls[i],
      ];

  @override
  Future<List<RuleRTicker>> fetchTickers24h() async => tickers;

  @override
  Future<Map<String, RuleRSymbolFilter>> fetchExchangeInfo() async => filters;

  @override
  Future<List<RuleRBar>> fetch4hKlines(String symbol, {int limit = 182}) async {
    klineCalls.add(symbol);
    klineLimits.add(limit);
    if (failKlines.contains(symbol)) throw Exception('klines down $symbol');
    final full = klines[symbol] ?? const <RuleRBar>[];
    if (full.length <= limit) return List<RuleRBar>.of(full);
    return full.sublist(full.length - limit);
  }
}

class FakeNotifier implements RuleRNotifier {
  final List<RuleRObservation> pushed = [];

  @override
  Future<void> push(RuleRObservation observation) async {
    pushed.add(observation);
  }
}

/// 两阶段队列的回归测试。
///
/// 核心不变量：**宇宙里的每个合约都必须被第一道检查一次**，
/// 不管它有没有 ticker、有没有快照、排序提示多低；本根没检查完就不推进
/// `lastScannedBar`，进程重启后接着走。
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

  List<RuleRBar> flatSeries() => barSeries(
        tailBarOpenUtc: barOpen,
        prevClose: 100,
        eventClose: 101,
        anchorClose: 100,
      )..add(formingBar(tailBarOpenUtc: barOpen, close: 101));

  List<RuleRBar> triggerSeries() => barSeries(tailBarOpenUtc: barOpen)
    ..add(formingBar(tailBarOpenUtc: barOpen, close: 122));

  Future<void> seedUniverse(List<String> symbols) async {
    await store.writeExchangeInfo(
      RuleRExchangeInfo(
        savedAtUtc: now,
        filters: {for (final s in symbols) s: filter(s)},
      ),
    );
  }

  test('522 个合约分 tick 跑完：一个都不漏，且排在最后的那条真事件照样被推出', () async {
    // 真事件故意排在宇宙的最后（名字 ZZZZUSDT，且没有 ticker → sortHint=0）
    final symbols = [for (var i = 0; i < 521; i++) 'M${i.toString().padLeft(3, '0')}USDT', 'ZZZZUSDT']
      ;
    expect(symbols.length, 522);
    await seedUniverse(symbols);

    // 只有 ZZZZ 有 ticker 之外的区分：其余全平，ZZZZ 是 +12.87%
    source.tickers = [
      for (final s in symbols)
        if (s != 'ZZZZUSDT')
          RuleRTicker(symbol: s, lastPrice: 101, lowPrice: 100, highPrice: 102),
    ];
    source.klines = {
      for (final s in symbols) s: s == 'ZZZZUSDT' ? triggerSeries() : flatSeries(),
    };

    final scanner = buildScanner(
      maxRequestsPerTick: 105,
      stageBReservedRequests: 12,
    );
    var outcome = await scanner.scanOnce(nowUtc: now);
    expect(outcome.requests, lessThanOrEqualTo(105));
    expect(outcome.completed, isFalse);
    expect(await store.readLastScannedBar(), isNull);
    expect(outcome.symbolsTotal, 522);

    var ticks = 1;
    while (!outcome.completed && ticks < 30) {
      outcome = await scanner.scanOnce(nowUtc: now);
      ticks++;
      expect(outcome.requests, lessThanOrEqualTo(105),
          reason: '每个 tick 都不许超预算');
    }

    expect(outcome.completed, isTrue);
    expect(outcome.symbolsChecked, 522, reason: '522 个合约全部检查过（无遗漏）');
    expect(outcome.candidates, 1);
    expect(outcome.evaluated, 1);
    expect(notifier.pushed.single.symbol, 'ZZZZUSDT',
        reason: '排在最后、没有排序提示的真事件也必须被推出');
    expect(source.stageACalls.toSet().length, 522);
    expect(source.stageBCalls, ['ZZZZUSDT']);
    expect(await store.readLastScannedBar(), barOpen);
    expect(await store.readPendingQueue(), isNull);
    // 预算：522 个第一道 + 1 个第二道 + ticker 1 ≈ 524
    expect(ticks, lessThanOrEqualTo(7), reason: '105/tick → 6 个 tick 左右跑完');
  });

  test('整根没检查完就绝不推进 lastScannedBar（下次 tick 继续）', () async {
    final symbols = [for (var i = 0; i < 40; i++) 'S$i USDT']
        .map((s) => s.replaceAll(' ', ''))
        .toList();
    await seedUniverse(symbols);
    source.tickers = [
      for (final s in symbols)
        RuleRTicker(symbol: s, lastPrice: 101, lowPrice: 100, highPrice: 102),
    ];
    source.klines = {for (final s in symbols) s: flatSeries()};

    final scanner = buildScanner(
      maxRequestsPerTick: 10,
      stageBReservedRequests: 2,
    );
    final first = await scanner.scanOnce(nowUtc: now);
    expect(first.completed, isFalse);
    expect(await store.readLastScannedBar(), isNull);
    expect(await store.readPendingQueue(), isNotNull);

    var outcome = first;
    while (!outcome.completed) {
      outcome = await scanner.scanOnce(nowUtc: now);
    }
    expect(outcome.symbolsChecked, 40);
    expect(await store.readLastScannedBar(), barOpen);
    expect(await store.readPendingQueue(), isNull);
  });

  test('进程被杀后重启（新 scanner 实例）继续同一个队列，不重头扫', () async {
    final symbols = [for (var i = 0; i < 30; i++) 'S$i USDT']
        .map((s) => s.replaceAll(' ', ''))
        .toList();
    await seedUniverse(symbols);
    source.tickers = [
      for (final s in symbols)
        RuleRTicker(symbol: s, lastPrice: 101, lowPrice: 100, highPrice: 102),
    ];
    source.klines = {for (final s in symbols) s: flatSeries()};

    final sc1 = buildScanner(maxRequestsPerTick: 10, stageBReservedRequests: 2);
    final first = await sc1.scanOnce(nowUtc: now);
    expect(first.completed, isFalse);
    final checkedBeforeRestart = first.symbolsChecked;
    expect(checkedBeforeRestart, greaterThan(0));
    expect(checkedBeforeRestart, lessThan(30));

    // 模拟进程重启：新实例 + 同一份 shared_preferences
    final sc2 = buildScanner(maxRequestsPerTick: 10, stageBReservedRequests: 2);
    var outcome = await sc2.scanOnce(nowUtc: now);
    expect(outcome.phase, 'continue');
    while (!outcome.completed) {
      outcome = await sc2.scanOnce(nowUtc: now);
    }

    expect(outcome.symbolsChecked, 30, reason: '累计检查数跨重启保留');
    // 每个合约在第一道里只被请求一次（不重复）
    expect(source.stageACalls.length, source.stageACalls.toSet().length);
    expect(source.stageACalls.toSet().length, 30);
  });

  test('跨到新根：放弃旧队列并打日志（不静默、不无限拖）', () async {
    await store.writePendingQueue(
      RuleRPendingQueue(
        barOpenTimeUtc: prevBarOpen,
        pendingSymbols: const [
          RuleRPendingSymbol(symbol: 'OLDUSDT', sortHint: 0.1),
        ],
        remaining: const [
          RuleRPendingCandidate(symbol: 'OLDCAND', estMove: 0.09),
        ],
        totalSymbols: 2,
      ),
    );
    await seedUniverse(['AAAUSDT']);
    source.klines = {'AAAUSDT': flatSeries()};

    final outcome = await buildScanner().scanOnce(nowUtc: now);

    expect(outcome.barOpenTimeUtc, barOpen, reason: '扫的是当前那根');
    expect(await store.readPendingQueue(), isNull, reason: '旧队列已清掉');
    expect(source.stageACalls, isNot(contains('OLDUSDT')));
    expect(source.stageBCalls, isNot(contains('OLDCAND')));
  });

  test('第一道失败的合约留在队列里重试，最多 3 次', () async {
    await seedUniverse(['AAAUSDT']);
    source.tickers = [
      const RuleRTicker(
          symbol: 'AAAUSDT', lastPrice: 101, lowPrice: 100, highPrice: 102),
    ];
    source.failKlines = {'AAAUSDT'};

    final scanner = buildScanner();
    var outcome = await scanner.scanOnce(nowUtc: now);
    expect(outcome.completed, isFalse);
    expect(outcome.symbolsFailed, 0);
    expect(outcome.pendingRemaining, 1, reason: '失败后留在队列，不是丢掉');

    var ticks = 1;
    while (!outcome.completed && ticks < 6) {
      outcome = await scanner.scanOnce(nowUtc: now);
      ticks++;
    }
    expect(outcome.completed, isTrue);
    expect(outcome.symbolsFailed, 1);
    expect(source.stageACalls.where((s) => s == 'AAAUSDT').length,
        RuleRScanner.maxAttempts);
  });

  test('60 个都命中时：候选跨 tick 逐个完整评估，每个恰好拉一次 182 根', () async {
    final symbols = [for (var i = 0; i < 60; i++) 'G${i.toString().padLeft(2, '0')}USDT'];
    await seedUniverse(symbols);
    source.tickers = [
      for (final s in symbols)
        RuleRTicker(symbol: s, lastPrice: 112, lowPrice: 100, highPrice: 113),
    ];
    source.klines = {for (final s in symbols) s: triggerSeries()};

    final scanner = buildScanner(
      maxRequestsPerTick: 30,
      stageBReservedRequests: 10,
    );
    var outcome = await scanner.scanOnce(nowUtc: now);
    expect(outcome.completed, isFalse);

    var ticks = 1;
    while (!outcome.completed && ticks < 30) {
      outcome = await scanner.scanOnce(nowUtc: now);
      ticks++;
    }

    expect(outcome.completed, isTrue);
    expect(outcome.symbolsChecked, 60);
    expect(outcome.candidates, 60);
    expect(outcome.evaluated, 60, reason: '60 个候选全部完整评估过');
    expect(notifier.pushed, hasLength(60));
    expect(source.stageBCalls.toSet().length, 60);
    expect(source.stageBCalls.length, 60, reason: '每个候选只完整评估一次');
  });
}
