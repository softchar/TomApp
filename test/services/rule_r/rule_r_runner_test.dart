import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/rule_r/rule_r_runner.dart';
import 'package:tomapp/models/rule_r_observation.dart';

/// 调度单测：4h 收盘后 60–120s 才扫、同一根只扫一次、重启后补扫。
void main() {
  // 事件根 open 2026-11-22 08:00 UTC，收盘 12:00 UTC
  final barOpen = DateTime.utc(2026, 11, 22, 8);
  final barClose = DateTime.utc(2026, 11, 22, 12);

  group('RuleRTime 4h 边界', () {
    test('floorToBoundary 取整到 UTC 00/04/08/12/16/20', () {
      expect(RuleRTime.floorToBoundary(DateTime.utc(2026, 11, 22, 13, 59)),
          DateTime.utc(2026, 11, 22, 12));
      expect(RuleRTime.floorToBoundary(DateTime.utc(2026, 11, 22, 16)),
          DateTime.utc(2026, 11, 22, 16));
      expect(RuleRTime.floorToBoundary(DateTime.utc(2026, 11, 22, 0, 0, 1)),
          DateTime.utc(2026, 11, 22, 0));
    });

    test('lastClosedBarOpen：收盘后 90s 指向刚收盘的那根', () {
      expect(
        RuleRTime.lastClosedBarOpen(barClose.add(const Duration(seconds: 90))),
        barOpen,
      );
      // 转换：本地时间也要按 UTC 处理
      final localNow = barClose.add(const Duration(seconds: 90)).toLocal();
      expect(RuleRTime.lastClosedBarOpen(localNow), barOpen);
    });
  });

  group('RuleRRunner.isDue', () {
    test('收盘后 < 60s 不扫（等下一条 tick）', () {
      expect(
        RuleRRunner.isDue(
            nowUtc: barClose.add(const Duration(seconds: 5)),
            lastScannedBar: null),
        isFalse,
      );
    });

    test('收盘后 60s（区间下界）开始可扫', () {
      expect(
        RuleRRunner.isDue(
            nowUtc: barClose.add(const Duration(seconds: 60)),
            lastScannedBar: null,
            postCloseDelay: const Duration(seconds: 60)),
        isTrue,
      );
    });

    test('默认延迟 90s：89s 不扫、90s 扫', () {
      expect(
        RuleRRunner.isDue(
            nowUtc: barClose.add(const Duration(seconds: 89)),
            lastScannedBar: null),
        isFalse,
      );
      expect(
        RuleRRunner.isDue(
            nowUtc: barClose.add(const Duration(seconds: 90)),
            lastScannedBar: null),
        isTrue,
      );
    });

    test('同一根扫过之后不再扫（靠时间戳去重，不靠计时器）', () {
      expect(
        RuleRRunner.isDue(
            nowUtc: barClose.add(const Duration(minutes: 30)),
            lastScannedBar: barOpen),
        isFalse,
      );
      expect(
        RuleRRunner.isDue(
            nowUtc: barClose.add(const Duration(minutes: 30)),
            lastScannedBar: barOpen.subtract(const Duration(hours: 4))),
        isTrue,
      );
    });

    test('下一根收盘后又是新的一轮', () {
      final nextClose = barClose.add(const Duration(hours: 4));
      expect(
        RuleRRunner.isDue(
            nowUtc: nextClose.add(const Duration(seconds: 90)),
            lastScannedBar: barOpen),
        isTrue,
      );
    });

    test('进程重启后补扫：落后多根时，到点立刻补扫最近一根', () {
      // 上次扫描停在 2 天前，现在正是某个 4h 根收盘后 5 分钟
      final now = barClose.add(const Duration(days: 2, minutes: 5));
      final bar = RuleRTime.lastClosedBarOpen(now);
      expect(
        RuleRRunner.isDue(
            nowUtc: now,
            lastScannedBar: barOpen.subtract(const Duration(days: 2))),
        isTrue,
      );
      expect(bar.isAfter(barOpen), isTrue);
    });
  });
}
