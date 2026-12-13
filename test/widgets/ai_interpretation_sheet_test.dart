import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/models/rebound_signal.dart';
import 'package:tomapp/providers/ai_analysis_provider.dart';
import 'package:tomapp/services/ai/ai_client.dart';
import 'package:tomapp/services/ai/ai_config.dart';
import 'package:tomapp/services/ai/ai_context_loader.dart';
import 'package:tomapp/services/ai/ai_settings.dart';
import 'package:tomapp/services/ai/ai_signal_context.dart';
import 'package:tomapp/widgets/ai_interpretation_sheet.dart';

import '../services/ai/ai_test_fixtures.dart';

class _FakeClient implements AiClient {
  final String text;
  _FakeClient(this.text);

  @override
  Future<AiCompletion> complete({
    required AiConfig config,
    required AiRequest request,
  }) async {
    return AiCompletion(
      text: text,
      promptTokens: 1600,
      completionTokens: 120,
      latency: const Duration(milliseconds: 5),
    );
  }
}

class _FakeLoader implements AiContextLoader {
  final AiSignalContext context;
  _FakeLoader(this.context);

  @override
  Future<AiSignalContext> load(ReboundSignal signal) async => context;
}

Widget _host(AiAnalysisProvider provider, ReboundSignal signal) {
  return MaterialApp(
    home: ChangeNotifierProvider<AiAnalysisProvider>.value(
      value: provider,
      child: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () => showAiInterpretationSheet(context, signal),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'ai_enabled': true,
      'ai_api_key': 'sk-test',
      'ai_model': 'deepseek-flash',
      'ai_base_url': 'https://api.deepseek.com',
      'ai_daily_limit': 50,
    });
  });

  testWidgets('云端成功后弹窗展示四段内容与用量脚注', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    final settings = AiSettings();
    await settings.load();
    final signal = buildTestSignal();
    final provider = AiAnalysisProvider(
      settings: settings,
      client: _FakeClient(validModelOutput),
      contextLoader: _FakeLoader(buildTestContext()),
    );

    await tester.pumpWidget(_host(provider, signal));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('AI 解读'), findsOneWidget);
    expect(find.text('发生了什么'), findsOneWidget);
    expect(find.text('反向证据'), findsOneWidget);
    expect(find.text('失效条件'), findsOneWidget);
    // 用量脚注带模型名与估算费用
    expect(find.textContaining('deepseek-flash'), findsOneWidget);
    expect(find.textContaining('tokens'), findsOneWidget);
    // 没有任何布局溢出异常
    expect(tester.takeException(), isNull);
  });

  testWidgets('未配置 key 时弹窗降级为本地摘要并给出指引', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    SharedPreferences.setMockInitialValues({'ai_enabled': true});
    final settings = AiSettings();
    await settings.load();
    final signal = buildTestSignal();
    final provider = AiAnalysisProvider(
      settings: settings,
      client: _FakeClient(validModelOutput),
      contextLoader: _FakeLoader(buildTestContext()),
    );

    await tester.pumpWidget(_host(provider, signal));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('本地规则摘要'), findsOneWidget);
    expect(find.textContaining('未调用云端模型'), findsOneWidget);
    expect(find.textContaining('AI 解读设置'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('狭窄屏宽（320）不溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    final settings = AiSettings();
    await settings.load();
    final signal = buildTestSignal();
    final provider = AiAnalysisProvider(
      settings: settings,
      client: _FakeClient(validModelOutput),
      contextLoader: _FakeLoader(buildTestContext()),
    );

    await tester.pumpWidget(_host(provider, signal));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('AI 解读'), findsOneWidget);
  });
}
