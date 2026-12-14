import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/rule_r/rule_r_alarm.dart';

void main() {
  group('RuleRAlarmPlan 排期计算', () {
    test('刚过边界 → 排这一根（12:00:00Z 之后是 12:01:30Z，不跳根）', () {
      final now = DateTime.utc(2026, 12, 13, 12, 0, 0);
      expect(
        RuleRAlarmPlan.nextBoundaryWake(now),
        DateTime.utc(2026, 12, 13, 12, 1, 30),
      );
    });

    test('边界中段 → 同样是下一根（15:59Z 也排 16:01:30Z）', () {
      final now = DateTime.utc(2026, 12, 13, 15, 59);
      expect(
        RuleRAlarmPlan.nextBoundaryWake(now),
        DateTime.utc(2026, 12, 13, 16, 1, 30),
      );
    });

    test('收盘后 90s 之内 → 还排这一根（不跳根）', () {
      // 16:00 收盘，16:01:00 还没到 16:01:30 → 排 16:01:30
      final now = DateTime.utc(2026, 12, 13, 16, 1, 0);
      expect(
        RuleRAlarmPlan.nextBoundaryWake(now),
        DateTime.utc(2026, 12, 13, 16, 1, 30),
      );
    });

    test('刚好等于唤醒时刻 → 排下一根（严格晚于 now，避免同一闹钟原地重排）', () {
      final now = DateTime.utc(2026, 12, 13, 16, 1, 30);
      expect(
        RuleRAlarmPlan.nextBoundaryWake(now),
        DateTime.utc(2026, 12, 13, 20, 1, 30),
      );
    });

    test('跨日：23:59Z → 次日 00:01:30Z（20:00 那根收盘 + 90s）', () {
      final now = DateTime.utc(2026, 12, 13, 23, 59);
      expect(
        RuleRAlarmPlan.nextBoundaryWake(now),
        DateTime.utc(2026, 12, 14, 0, 1, 30),
      );
    });

    test('跨月/跨年也对（12-31 23:00Z → 01-01 00:01:30Z）', () {
      final now = DateTime.utc(2026, 12, 31, 23, 0);
      expect(
        RuleRAlarmPlan.nextBoundaryWake(now),
        DateTime.utc(2027, 1, 1, 0, 1, 30),
      );
    });

    test('一天里的 6 个边界都能被排到（00/04/08/12/16/20 + 90s）', () {
      final expected = <DateTime>[
        DateTime.utc(2026, 12, 13, 0, 1, 30),
        DateTime.utc(2026, 12, 13, 4, 1, 30),
        DateTime.utc(2026, 12, 13, 8, 1, 30),
        DateTime.utc(2026, 12, 13, 12, 1, 30),
        DateTime.utc(2026, 12, 13, 16, 1, 30),
        DateTime.utc(2026, 12, 13, 20, 1, 30),
      ];
      for (final want in expected) {
        // 每根收盘前 1 秒发问，应该排到这根
        final ask = want.subtract(const Duration(seconds: 91));
        expect(RuleRAlarmPlan.nextBoundaryWake(ask), want, reason: 'ask=$ask');
      }
    });

    test('重试排期：pending 未清空 → 10 分钟后', () {
      final now = DateTime.utc(2026, 12, 13, 12, 1, 40);
      expect(
        RuleRAlarmPlan.retryWake(now),
        DateTime.utc(2026, 12, 13, 12, 11, 40),
      );
      expect(RuleRAlarmPlan.retryInterval, const Duration(minutes: 10));
    });

    test('nextWake：pending 优先（重试早于下一根边界）', () {
      final now = DateTime.utc(2026, 12, 13, 12, 1, 40);
      expect(
        RuleRAlarmPlan.nextWake(nowUtc: now, pending: true),
        DateTime.utc(2026, 12, 13, 12, 11, 40),
      );
      expect(
        RuleRAlarmPlan.nextWake(nowUtc: now, pending: false),
        DateTime.utc(2026, 12, 13, 16, 1, 30),
      );
    });

    test('唤醒时刻 = 4h 边界收盘 + postCloseDelay', () {
      expect(RuleRAlarmPlan.postCloseDelay, const Duration(seconds: 90));
      final now = DateTime.utc(2026, 12, 13, 8, 0, 1);
      final wake = RuleRAlarmPlan.nextBoundaryWake(now);
      // 08:01:30 - 90s = 08:00:00（正好是 04:00 那根的收盘时刻）
      final close = wake.subtract(RuleRAlarmPlan.postCloseDelay);
      expect(close, DateTime.utc(2026, 12, 13, 8, 0, 0));
      expect(close.hour % 4, 0, reason: '收盘时刻必须落在 4h 边界上');
    });
  });
}
