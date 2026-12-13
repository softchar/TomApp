import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/ai/ai_grounding_check.dart';
import 'package:tomapp/services/ai/ai_interpretation.dart';

import 'ai_test_fixtures.dart';

void main() {
  group('AiGroundingCheck', () {
    final allowed = AiGroundingCheck.allowedNumbers(buildTestContext());

    test('引用输入中已有的数字通过', () {
      final result = AiInterpretationParser.parse(validModelOutput);
      final grounding = AiGroundingCheck.check(
        interpretation: result.value!,
        allowed: allowed,
      );
      expect(grounding.ok, isTrue, reason: grounding.ungrounded.join(','));
    });

    test('编造的价格被拦下', () {
      final result = AiInterpretationParser.parse(hallucinatingModelOutput);
      final grounding = AiGroundingCheck.check(
        interpretation: result.value!,
        allowed: allowed,
      );
      expect(grounding.ok, isFalse);
      expect(grounding.ungrounded, contains('3389.77'));
    });

    test('比例换算成百分比不误报（0.62 → 62）', () {
      const interpretation = AiInterpretation(
        summary: '回补比例 0.62，即 62%',
        evidenceFor: ['62% 的回补'],
        evidenceAgainst: ['仍有 38% 未回补'],
        invalidation: '跌破 3044.10 失效',
      );
      final grounding = AiGroundingCheck.check(
        interpretation: interpretation,
        allowed: allowed,
      );
      expect(grounding.ungrounded, isEmpty,
          reason: grounding.ungrounded.join(','));
    });

    test('四舍五入到整数不误报（3128.44 → 3128）', () {
      const interpretation = AiInterpretation(
        summary: '收盘价约 3128',
        evidenceFor: ['entryPrice 约为 3128'],
        evidenceAgainst: ['距离低点 3044 只有少量空间'],
        invalidation: '跌破 3044 失效',
      );
      final grounding = AiGroundingCheck.check(
        interpretation: interpretation,
        allowed: allowed,
      );
      expect(grounding.ungrounded, isEmpty,
          reason: grounding.ungrounded.join(','));
    });

    test('小整数计数用词不误报（"2 条证据"）', () {
      const interpretation = AiInterpretation(
        summary: '共 3 条支持证据、2 条反向证据',
        evidenceFor: ['a'],
        evidenceAgainst: ['b'],
        invalidation: '跌破 3044.10 失效',
      );
      final grounding = AiGroundingCheck.check(
        interpretation: interpretation,
        allowed: allowed,
      );
      expect(grounding.ungrounded, isEmpty,
          reason: grounding.ungrounded.join(','));
    });

    test('资金费率按千分位百分数展示不误报（0.00031 → 0.031）', () {
      const interpretation = AiInterpretation(
        summary: '资金费率 0.031%',
        evidenceFor: ['fundingRate 0.031%'],
        evidenceAgainst: ['数值极小'],
        invalidation: '跌破 3044.10 失效',
      );
      final grounding = AiGroundingCheck.check(
        interpretation: interpretation,
        allowed: allowed,
      );
      expect(grounding.ungrounded, isEmpty,
          reason: grounding.ungrounded.join(','));
    });

    test('白名单含舍入与百分比变体', () {
      // 0.62 已在 metrics 中，62 应可由变体命中
      expect(AiGroundingCheck.isGrounded(62, allowed), isTrue);
      expect(AiGroundingCheck.isGrounded(3128, allowed), isTrue);
      // 完全不相关的数字应被拒
      expect(AiGroundingCheck.isGrounded(98765.43, allowed), isFalse);
    });

    test('抽取数字时忽略嵌入字符的数字串', () {
      final numbers = AiGroundingCheck.extractNumbers('15m 周期内 2.53 倍');
      expect(numbers, contains(15.0));
      expect(numbers, contains(2.53));
    });
  });
}
