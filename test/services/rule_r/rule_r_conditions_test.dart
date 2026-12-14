import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_conditions.dart';

void main() {
  final now = DateTime.utc(2026, 12, 14, 6, 30);
  final bar = DateTime.utc(2026, 12, 14, 4);

  RuleRLastScan healthyScan() => RuleRLastScan(
        barOpenTimeUtc: bar,
        atUtc: now.subtract(const Duration(minutes: 15)),
        phase: 'start',
        completed: true,
        wasAlarmWake: true,
        isBoundary: true,
        symbolsTotal: 522,
        symbolsChecked: 522,
        candidates: 6,
        evaluated: 6,
        triggered: 1,
        pushed: 1,
        failed: 0,
        requests: 530,
        networkDown: false,
        lastSuccessAtUtc: now.subtract(const Duration(minutes: 15)),
      );

  RuleRConditionInput input({
    bool? canExact = true,
    bool? batteryIgnoring = true,
    RuleRLastScan? lastScan,
    int streak = 0,
  }) =>
      RuleRConditionInput(
        canExact: canExact,
        batteryIgnoring: batteryIgnoring,
        lastScan: lastScan ?? healthyScan(),
        networkFailStreak: streak,
        nowUtc: now,
      );

  RuleRConditionItem pick(List<RuleRConditionItem> items, String key) =>
      items.firstWhere((i) => i.key == key);

  group('RuleRConditions 四项判定', () {
    test('全绿：权限有、白名单有、网络正常、扫描完成', () {
      final items = RuleRConditions.evaluate(input());

      expect(items.map((i) => i.key).toList(),
          ['alarm', 'battery', 'network', 'lastScan'],
          reason: '顺序固定，UI 直接按顺序渲染');
      expect(items.every((i) => i.level == RuleRConditionLevel.ok), isTrue,
          reason: items.map((i) => i.toString()).join(' / '));
      expect(pick(items, 'alarm').detail, contains('准点'));
      expect(pick(items, 'lastScan').detail, contains('15 分钟前'));
      expect(pick(items, 'lastScan').detail, contains('检查 522/522'));
      expect(pick(items, 'lastScan').detail, contains('边界'));
    });

    test('单项红：没有精确闹钟权限 → alarm 红，其它仍绿', () {
      final items = RuleRConditions.evaluate(input(canExact: false));

      final alarm = pick(items, 'alarm');
      expect(alarm.level, RuleRConditionLevel.bad);
      expect(alarm.isBlocking, isTrue);
      expect(alarm.detail, contains('未授权'));
      expect(alarm.detail, contains('4 分钟'));
      expect(pick(items, 'battery').level, RuleRConditionLevel.ok);
      expect(pick(items, 'network').level, RuleRConditionLevel.ok);
      expect(pick(items, 'lastScan').level, RuleRConditionLevel.ok);
    });

    test('全红：无权限 + 无白名单 + 网络连续失败 + 上次扫描 networkDown', () {
      final badScan = RuleRLastScan(
        barOpenTimeUtc: bar,
        atUtc: now.subtract(const Duration(hours: 2)),
        symbolsTotal: 0,
        requests: 1,
        networkDown: true,
        completed: false,
        lastSuccessAtUtc: now.subtract(const Duration(days: 1)),
      );
      final items = RuleRConditions.evaluate(input(
        canExact: false,
        batteryIgnoring: false,
        lastScan: badScan,
        streak: 3,
      ));

      expect(pick(items, 'alarm').level, RuleRConditionLevel.bad);
      expect(pick(items, 'battery').level, RuleRConditionLevel.warn,
          reason: '电池优化缺失是「有风险但还能跑」，不是阻塞');
      expect(pick(items, 'network').level, RuleRConditionLevel.bad);
      expect(pick(items, 'network').detail, contains('连续失败 3 次'));
      expect(pick(items, 'network').detail, contains('代理'));
      expect(pick(items, 'lastScan').level, RuleRConditionLevel.bad);
      expect(pick(items, 'lastScan').detail, contains('未完成'));

      // 三项非绿里至少两项是阻塞
      expect(items.where((i) => i.level == RuleRConditionLevel.bad).length,
          3);
    });

    test('从未扫描过：网络与上次扫描都是「未知」，不当成故障', () {
      final items = RuleRConditions.evaluate(RuleRConditionInput(
        canExact: true,
        batteryIgnoring: true,
        lastScan: null,
        nowUtc: now,
      ));

      expect(pick(items, 'network').level, RuleRConditionLevel.unknown);
      expect(pick(items, 'network').detail, contains('还没扫描过'));
      expect(pick(items, 'lastScan').level, RuleRConditionLevel.unknown);
      expect(pick(items, 'lastScan').detail, contains('还没扫描过'));
      expect(pick(items, 'alarm').level, RuleRConditionLevel.ok);
      expect(items.where((i) => i.level == RuleRConditionLevel.bad), isEmpty,
          reason: '「没跑过」不等于「跑不了」，不能报红吓人');
    });

    test('查不到权限/电池（通道不可用）→ 未知，不误报红', () {
      final items = RuleRConditions.evaluate(RuleRConditionInput(
        canExact: null,
        batteryIgnoring: null,
        lastScan: healthyScan(),
        nowUtc: now,
      ));

      expect(pick(items, 'alarm').level, RuleRConditionLevel.unknown);
      expect(pick(items, 'battery').level, RuleRConditionLevel.unknown);
      expect(items.where((i) => i.level == RuleRConditionLevel.bad), isEmpty);
    });

    test('剔除窗口的扫描：lastScan 仍是绿（按规则本来就不评估）', () {
      final skip = RuleRLastScan(
        barOpenTimeUtc: DateTime.utc(2026, 12, 13, 20),
        atUtc: now.subtract(const Duration(minutes: 5)),
        phase: 'skip-window',
        completed: true,
        requests: 0,
        lastSuccessAtUtc: now.subtract(const Duration(minutes: 5)),
      );
      final items = RuleRConditions.evaluate(input(lastScan: skip));

      final lastScan = pick(items, 'lastScan');
      expect(lastScan.level, RuleRConditionLevel.ok);
      expect(lastScan.detail, contains('剔除窗口'));
    });

    test('有候选失败（failed>0）→ lastScan 橙，但不是阻塞', () {
      final withFailure = RuleRLastScan(
        barOpenTimeUtc: bar,
        atUtc: now.subtract(const Duration(minutes: 3)),
        completed: true,
        symbolsTotal: 522,
        symbolsChecked: 520,
        failed: 2,
        requests: 530,
        lastSuccessAtUtc: now.subtract(const Duration(minutes: 3)),
      );
      final items = RuleRConditions.evaluate(input(lastScan: withFailure));

      expect(pick(items, 'lastScan').level, RuleRConditionLevel.warn);
      expect(pick(items, 'lastScan').isBlocking, isFalse);
    });

    test('上次成功时间按 UTC+8 展示', () {
      final scan = healthyScan();
      final items = RuleRConditions.evaluate(input(lastScan: scan));
      // 06:30Z - 15min = 06:15Z → 北京 14:15
      expect(pick(items, 'network').detail, contains('14:15'));
    });

    test('从来没成功拿到数据（只跑到剔除窗口）→ 网络「未知」而不是「正常」', () {
      final skipOnly = RuleRLastScan(
        barOpenTimeUtc: DateTime.utc(2026, 12, 13, 20),
        atUtc: now.subtract(const Duration(seconds: 30)),
        phase: 'skip-window',
        completed: true,
        requests: 0,
        // lastSuccessAtUtc 为空
      );
      final items = RuleRConditions.evaluate(input(lastScan: skipOnly));

      final network = pick(items, 'network');
      expect(network.level, RuleRConditionLevel.unknown,
          reason: '没成功过就不能报「正常」，否则用户以为网络没问题');
      expect(network.detail, contains('还没成功拿到过数据'));
    });
  });
}
