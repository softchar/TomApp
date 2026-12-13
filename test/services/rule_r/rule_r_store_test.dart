import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';
import 'package:tomapp/models/rule_r_observation.dart';

/// 本地持久化单测：lastScannedBar / 24h 冷却 / 纸面记录 / 快照 / exchangeInfo 缓存。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('RuleRStore', () {
    test('lastScannedBar 往返（UTC 毫秒）', () async {
      final store = RuleRStore();
      expect(await store.readLastScannedBar(), isNull);

      final bar = DateTime.utc(2026, 11, 22, 8);
      await store.writeLastScannedBar(bar);

      final read = await store.readLastScannedBar();
      expect(read, bar);
      expect(read!.isUtc, isTrue);
    });

    test('24h 冷却：写入后可读，过期条目在下次写入时被清理', () async {
      final store = RuleRStore();
      final now = DateTime.utc(2026, 11, 22, 12);
      await store.writeCooldown('AAAUSDT', now);
      await store.writeCooldown(
        'OLDUSDT',
        now.subtract(const Duration(days: 2)),
      );

      var map = await store.readCooldowns();
      expect(map['AAAUSDT'], now);

      // 再写一条（触发清理）：两天前的条目应被移除
      await store.writeCooldown('BBBUSDT', now);
      map = await store.readCooldowns();
      expect(map.containsKey('AAAUSDT'), isTrue);
      expect(map.containsKey('BBBUSDT'), isTrue);
      expect(map.containsKey('OLDUSDT'), isFalse);
    });

    test('纸面记录：追加后可按 JSON 数组读回，字段齐全', () async {
      final store = RuleRStore();
      final now = DateTime.utc(2026, 11, 22, 12, 1, 30);
      final record = RuleRObservation(
        symbol: 'PIEVERSEUSDT',
        barOpenTimeUtc: DateTime.utc(2026, 11, 22, 8),
        barCloseTimeUtc: DateTime.utc(2026, 11, 22, 12),
        entry: 4.3115,
        stop: 3.5785,
        target: 4.7858,
        movePct: 12.91,
        volRatio: 6.65,
        prior20Pct: 8.24,
        liqUsdt: 62000000,
        pushedAt: now,
        tickSize: 0.0001,
      );
      await store.appendPaperRecord(record);

      final records = await store.readPaperRecords();
      expect(records, hasLength(1));
      final r = records.single;
      expect(r.symbol, 'PIEVERSEUSDT');
      expect(r.barOpenTimeUtc, DateTime.utc(2026, 11, 22, 8));
      expect(r.barCloseTimeUtc, DateTime.utc(2026, 11, 22, 12));
      expect(r.entry, closeTo(4.3115, 1e-9));
      expect(r.stop, closeTo(3.5785, 1e-9));
      expect(r.target, closeTo(4.7858, 1e-9));
      expect(r.movePct, closeTo(12.91, 1e-9));
      expect(r.volRatio, closeTo(6.65, 1e-9));
      expect(r.prior20Pct, closeTo(8.24, 1e-9));
      expect(r.liqUsdt, closeTo(62000000, 1e-3));
      expect(r.pushedAt, now);
    });

    test('纸面记录：多条按顺序追加', () async {
      final store = RuleRStore();
      final now = DateTime.utc(2026, 11, 22, 12);
      for (final symbol in ['AAAUSDT', 'BBBUSDT', 'CCCUSDT']) {
        await store.appendPaperRecord(
          RuleRObservation(
            symbol: symbol,
            barOpenTimeUtc: DateTime.utc(2026, 11, 22, 8),
            barCloseTimeUtc: DateTime.utc(2026, 11, 22, 12),
            entry: 1,
            stop: 0.83,
            target: 1.11,
            movePct: 9,
            volRatio: 4,
            prior20Pct: 7,
            liqUsdt: 1e7,
            pushedAt: now,
          ),
        );
      }
      final records = await store.readPaperRecords();
      expect(records.map((r) => r.symbol).toList(),
          ['AAAUSDT', 'BBBUSDT', 'CCCUSDT']);
    });

    test('快照往返：barOpenTime + 价格表', () async {
      final store = RuleRStore();
      final snapshot = RuleRSnapshot(
        barOpenTimeUtc: DateTime.utc(2026, 11, 22, 4),
        prices: {'AAAUSDT': 1.5, 'BBBUSDT': 2.25},
      );
      await store.writeSnapshot(snapshot);

      final read = await store.readSnapshot();
      expect(read, isNotNull);
      expect(read!.barOpenTimeUtc, DateTime.utc(2026, 11, 22, 4));
      expect(read.prices['AAAUSDT'], closeTo(1.5, 1e-12));
      expect(read.prices['BBBUSDT'], closeTo(2.25, 1e-12));
    });

    test('exchangeInfo 缓存：24h 内有效，超过后过期', () async {
      final store = RuleRStore();
      final savedAt = DateTime.utc(2026, 11, 22, 0);
      await store.writeExchangeInfo(
        RuleRExchangeInfo(
          savedAtUtc: savedAt,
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

      final fresh = await store.readFreshExchangeInfo(
        savedAt.add(const Duration(hours: 23)),
      );
      expect(fresh, isNotNull);
      expect(fresh!.filters['AAAUSDT']!.tickSize, '0.0001');

      final expired = await store.readFreshExchangeInfo(
        savedAt.add(const Duration(hours: 25)),
      );
      expect(expired, isNull);
    });

    test('空/损坏数据不抛异常（返回默认值）', () async {
      SharedPreferences.setMockInitialValues({
        RuleRStore.keyCooldowns: 'not-json',
        RuleRStore.keyPaperRecords: '[1,2,3]',
        RuleRStore.keySnapshot: 'oops',
      });
      final store = RuleRStore();
      expect(await store.readCooldowns(), isEmpty);
      expect(await store.readPaperRecords(), isEmpty);
      expect(await store.readSnapshot(), isNull);
      expect(await store.readLastScannedBar(), isNull);
    });
  });
}
