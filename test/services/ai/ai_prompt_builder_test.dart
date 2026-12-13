import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/ai/ai_prompt_builder.dart';
import 'package:tomapp/services/ai/ai_signal_context.dart';

import 'ai_test_fixtures.dart';

void main() {
  group('AiPromptBuilder', () {
    test('system prompt 必含三条红线与字段字典', () {
      final ctx = buildTestContext();
      final prompt = AiPromptBuilder.build(ctx);

      expect(prompt.system, contains('只能使用【输入】里出现过的数字'));
      expect(prompt.system, contains('禁止给出价格预测'));
      expect(prompt.system, contains('evidence_against（反向证据）必须至少 1 条'));
      // 字段字典只列实际出现的字段
      expect(prompt.system, contains('dropMagnitude'));
      expect(prompt.system, contains('ATR 倍数'));
      // 不该出现未出现的字段解释
      expect(prompt.system, isNot(contains('barsSinceDropEnd')));
    });

    test('user payload 带上全部数值与 K 线', () {
      final ctx = buildTestContext();
      final prompt = AiPromptBuilder.build(ctx);

      expect(prompt.user, contains('ETHUSDT'));
      expect(prompt.user, contains('"dropMagnitude":2.53'));
      expect(prompt.user, contains('${AiSignalContext.maxBars} 根已收盘 K 线'));
      // 每根 K 线压成 6 元素数组
      expect(prompt.user, contains('[${ctx.bars.first.openTimeMs}'));
    });

    test('prompt 版本号非 0（缓存键依赖它失效）', () {
      expect(AiPromptBuilder.version, greaterThan(0));
    });

    test('规则 R 上下文注入规则 R 字段字典，不混入反弹字段', () {
      final prompt = AiPromptBuilder.build(buildRuleRTestContext());

      expect(prompt.system, contains('barsSinceEvent'));
      expect(prompt.system, contains('灾难止损'));
      expect(prompt.system, isNot(contains('dropMagnitude')));
      expect(prompt.system, isNot(contains('死猫')));
      expect(prompt.user, contains('观察提醒'));
      expect(prompt.user, contains('"move":0.1291'));
      expect(prompt.user, contains('RIVERUSDT'));
    });

    test('镜像 40 根 K 线时 token 规模在预算内（字符数上界）', () {
      final ctx = buildTestContext();
      final prompt = AiPromptBuilder.build(ctx);
      final chars = prompt.system.length + prompt.user.length;
      // 保守上界：一次解读的请求体不超过 4000 字符（≈2.4k token）
      expect(chars, lessThan(4000));
    });
  });
}
