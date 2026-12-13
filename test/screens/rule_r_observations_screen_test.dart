import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/providers/ai_analysis_provider.dart';
import 'package:tomapp/screens/rule_r_observations_screen.dart';
import 'package:tomapp/services/ai/ai_settings.dart';
import 'package:tomapp/services/ai/ai_rule_r_loader.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';

import '../services/ai/ai_test_fixtures.dart';

Widget _host(AiAnalysisProvider provider) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<AiAnalysisProvider>.value(value: provider),
      ChangeNotifierProvider<AiSettings>.value(value: provider.settings),
    ],
    child: const MaterialApp(home: RuleRObservationsScreen()),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // 一条纸面记录 + AI 未配置（走降级路径，无需真实 key）
    SharedPreferences.setMockInitialValues({
      RuleRStore.keyPaperRecords:
          jsonEncode([buildTestObservation().toJson()]),
      'ai_enabled': false,
    });
  });

  testWidgets('列表渲染记录，点击打开 AI 弹窗并降级为本地摘要', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    final settings = AiSettings();
    await settings.load();
    // 离线装载器：不联网，验证「无行情也能出摘要」的降级路径
    final provider = AiAnalysisProvider(
      settings: settings,
      ruleRContextLoader: RuleRAiContextLoader(
        klineFetcher: ({required symbol, required interval, required limit}) async =>
            <dynamic>[],
        clock: () => DateTime.utc(2026, 12, 13, 12),
      ),
    );

    await tester.pumpWidget(_host(provider));
    await tester.pumpAndSettle();

    // 记录行关键信息
    expect(find.text('RIVERUSDT'), findsOneWidget);
    expect(find.textContaining('4h +12.91%'), findsOneWidget);
    expect(find.textContaining('量比 3.42'), findsOneWidget);
    expect(find.textContaining('入场 4.3115'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 点击 → AI 弹窗（未配置 → 本地摘要）
    await tester.tap(find.text('RIVERUSDT'));
    await tester.pumpAndSettle();
    expect(find.text('AI 解读'), findsOneWidget);
    expect(find.text('本地规则摘要'), findsOneWidget);
    expect(find.textContaining('未调用云端模型'), findsOneWidget);
    expect(find.textContaining('本根涨跌 12.9%'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('无记录时显示空态', (tester) async {
    SharedPreferences.setMockInitialValues({'ai_enabled': false});
    final settings = AiSettings();
    await settings.load();
    final provider = AiAnalysisProvider(settings: settings);

    await tester.pumpWidget(_host(provider));
    await tester.pumpAndSettle();

    expect(find.text('暂无观察记录'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
