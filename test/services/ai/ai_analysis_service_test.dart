import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/services/ai/ai_analysis_service.dart';
import 'package:tomapp/services/ai/ai_client.dart';
import 'package:tomapp/services/ai/ai_config.dart';

import 'ai_test_fixtures.dart';

/// 可注入的假客户端：只数调用次数并顺序返回预设文本。
class _FakeClient implements AiClient {
  int calls = 0;
  final List<String> responses;
  AiException? failWith;

  _FakeClient(this.responses, {this.failWith});

  @override
  Future<AiCompletion> complete({
    required AiConfig config,
    required AiRequest request,
  }) async {
    calls++;
    if (failWith != null) throw failWith!;
    final text = responses[(calls - 1).clamp(0, responses.length - 1)];
    return AiCompletion(
      text: text,
      promptTokens: 100,
      completionTokens: 50,
      latency: const Duration(milliseconds: 10),
    );
  }
}

const _enabledConfig = AiConfig(
  enabled: true,
  apiKey: 'sk-test',
  model: 'deepseek-flash',
  dailyLimit: 5,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  AiAnalysisService buildService(_FakeClient client, {AiConfig? config}) {
    return AiAnalysisService(
      client: client,
      configProvider: () => config ?? _enabledConfig,
      clock: () => DateTime.utc(2026, 12, 13, 8, 20),
    );
  }

  group('AiAnalysisService', () {
    test('总开关关闭：0 次调用，返回本地摘要', () async {
      final client = _FakeClient([validModelOutput]);
      final service = buildService(
        client,
        config: const AiConfig(enabled: false),
      );
      final outcome = await service.analyze(buildTestContext());

      expect(outcome.kind, AiOutcomeKind.disabled);
      expect(client.calls, 0);
      expect(outcome.fallbackText, contains('未调用云端模型'));
    });

    test('未填 key：0 次调用', () async {
      final client = _FakeClient([validModelOutput]);
      final service = buildService(
        client,
        config: const AiConfig(enabled: true, apiKey: ''),
      );
      final outcome = await service.analyze(buildTestContext());

      expect(outcome.kind, AiOutcomeKind.notConfigured);
      expect(client.calls, 0);
    });

    test('成功一次后命中缓存，不再调用', () async {
      final client = _FakeClient([validModelOutput]);
      final service = buildService(client);

      final first = await service.analyze(buildTestContext());
      expect(first.kind, AiOutcomeKind.success);
      expect(first.record, isNotNull);

      final second = await service.analyze(buildTestContext());
      expect(second.kind, AiOutcomeKind.fromCache);
      expect(client.calls, 1);
    });

    test('forceRefresh 绕过缓存（多花一次调用）', () async {
      final client = _FakeClient([validModelOutput]);
      final service = buildService(client);

      await service.analyze(buildTestContext());
      await service.analyze(buildTestContext(), forceRefresh: true);
      expect(client.calls, 2);
    });

    test('结构非法时重试一次，仍失败则降级', () async {
      final client = _FakeClient(['不是 JSON', '还是不是 JSON']);
      final service = buildService(client);

      final outcome = await service.analyze(buildTestContext());
      expect(client.calls, 2);
      expect(outcome.kind, AiOutcomeKind.parseError);
      expect(outcome.fallbackText, isNotEmpty);
    });

    test('第一次结构非法、第二次合法 → 成功', () async {
      final client = _FakeClient(['不是 JSON', validModelOutput]);
      final service = buildService(client);

      final outcome = await service.analyze(buildTestContext());
      expect(client.calls, 2);
      expect(outcome.kind, AiOutcomeKind.success);
    });

    test('编造数字时重试一次并降级，且列出可疑数字', () async {
      final client = _FakeClient(
          [hallucinatingModelOutput, hallucinatingModelOutput]);
      final service = buildService(client);

      final outcome = await service.analyze(buildTestContext());
      expect(client.calls, 2);
      expect(outcome.kind, AiOutcomeKind.ungrounded);
      expect(outcome.ungroundedNumbers, contains('3389.77'));
      expect(outcome.message, contains('3389.77'));
    });

    test('每日上限为 0：不调用、直接降级为 overBudget', () async {
      final client = _FakeClient([validModelOutput]);
      final service = buildService(
        client,
        config: _enabledConfig.copyWith(dailyLimit: 0),
      );
      final outcome = await service.analyze(buildTestContext());

      expect(client.calls, 0);
      expect(outcome.kind, AiOutcomeKind.overBudget);
      expect(outcome.fallbackText, isNotEmpty);
    });

    test('网络错误：不重试，直接降级', () async {
      final client = _FakeClient(
        [validModelOutput],
        failWith: const AiException(AiErrorKind.network, 'dns fail'),
      );
      final service = buildService(client);

      final outcome = await service.analyze(buildTestContext());
      expect(client.calls, 1);
      expect(outcome.kind, AiOutcomeKind.aiError);
      expect(outcome.message, contains('网络不可达'));
    });

    test('鉴权失败提示去改设置', () async {
      final client = _FakeClient(
        [validModelOutput],
        failWith: const AiException(AiErrorKind.auth, 'HTTP 401', statusCode: 401),
      );
      final service = buildService(client);

      final outcome = await service.analyze(buildTestContext());
      expect(outcome.kind, AiOutcomeKind.aiError);
      expect(outcome.message, contains('API Key'));
    });

    test('行情不可用（无 K 线）：不调用模型、降级为 noMarketData', () async {
      final client = _FakeClient([validModelOutput]);
      final service = buildService(client);
      final ctx = buildTestContext(barCount: 0);

      final outcome = await service.analyze(ctx);
      expect(client.calls, 0);
      expect(outcome.kind, AiOutcomeKind.noMarketData);
      expect(outcome.fallbackText, isNotEmpty);
    });

    test('任何分支的 fallbackText 都非空（UI 永远有内容）', () async {
      final cases = <_FakeClient>[
        _FakeClient([validModelOutput],
            failWith: const AiException(AiErrorKind.timeout, 'timeout')),
        _FakeClient(['坏', '坏']),
      ];
      for (final client in cases) {
        final outcome = await buildService(client).analyze(buildTestContext());
        expect(outcome.fallbackText, isNotEmpty);
      }
    });
  });
}
