import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/retention_policy.dart';

void main() {
  group('RetentionPolicy.isDue', () {
    final now = DateTime.utc(2026, 12, 14, 10, 0);

    test('从未清理过 → 立即该清', () {
      expect(RetentionPolicy.isDue(null, now), isTrue);
    });

    test('不足 24 小时 → 不清', () {
      expect(
        RetentionPolicy.isDue(now.subtract(const Duration(hours: 23)), now),
        isFalse,
      );
    });

    test('超过 24 小时 → 该清', () {
      expect(
        RetentionPolicy.isDue(now.subtract(const Duration(hours: 25)), now),
        isTrue,
      );
    });

    test('恰好 24 小时视为该清（边界包含）', () {
      expect(
        RetentionPolicy.isDue(now.subtract(const Duration(hours: 24)), now),
        isTrue,
      );
    });

    test('时间回拨（lastPrune 在未来）不该清，避免反复做无用 DELETE', () {
      expect(
        RetentionPolicy.isDue(now.add(const Duration(hours: 5)), now),
        isFalse,
      );
    });

    test('小于 1 天间隔在 4h 间隔下也按同一规则判断', () {
      expect(
        RetentionPolicy.isDue(
          now.subtract(const Duration(hours: 3)),
          now,
          interval: const Duration(hours: 4),
        ),
        isFalse,
      );
      expect(
        RetentionPolicy.isDue(
          now.subtract(const Duration(hours: 5)),
          now,
          interval: const Duration(hours: 4),
        ),
        isTrue,
      );
    });
  });
}
