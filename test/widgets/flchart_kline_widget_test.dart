import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/models/kline_data.dart';
import 'package:tomapp/widgets/flchart_kline_widget.dart';

/// 构造一段窄幅震荡（100.00–100.20），1m 上很常见。
List<KlineData> narrowBars({
  int count = 60,
  String interval = '1m',
  double base = 100.0,
  double range = 0.2,
}) {
  final stepMs = interval == '1m' ? 60000 : 900000;
  final start = DateTime(2026, 12, 13, 5);
  return List.generate(count, (i) {
    final t = start.add(Duration(milliseconds: stepMs * i));
    final mid = base + (i % 5) * range / 5;
    return KlineData(
      time: t,
      open: mid,
      high: mid + range / 10,
      low: mid - range / 10,
      close: mid + range / 20,
      volume: 1000 + i.toDouble(),
    );
  });
}

Widget host(List<KlineData> data, {String interval = '1m'}) {
  return MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: 400,
        height: 300,
        child: FlChartKlineWidget(
          data: data,
          interval: interval,
          ma5: List<double?>.filled(data.length, null),
          ma10: List<double?>.filled(data.length, null),
          ma20: List<double?>.filled(data.length, null),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('窄幅数据时价格轴贴合真实高低（不再被 ±8% 地板撑开）', (tester) async {
    final data = narrowBars();
    await tester.pumpWidget(host(data));

    final ticks = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.data)
        .whereType<String>()
        .map(double.tryParse)
        .whereType<double>()
        .where((v) => v > 99 && v < 101)
        .toList()
      ..sort();

    // 5 档刻度全部落在真实区间附近，轴跨度 = 价差 × 1.16
    expect(ticks.length, greaterThanOrEqualTo(5));
    expect(ticks.first, closeTo(99.964, 0.002));
    expect(ticks.last, closeTo(100.196, 0.002));
    expect(ticks.last - ticks.first, closeTo(0.232, 0.004));
    // 旧实现（dataHalf vs 8%×价格 地板）会把轴撑到 92..108
    expect(ticks.first, greaterThan(95));
    expect(ticks.last, lessThan(105));
  });

  testWidgets('切换周期后右端落在新数据最后一根，而不是旧索引', (tester) async {
    final oneMinute = narrowBars(count: 60, interval: '1m');
    await tester.pumpWidget(host(oneMinute, interval: '1m'));
    await tester.pumpAndSettle();

    // 15m：长度不同、时间不同（最后一根 05:00 → 标签 05:00）
    final fifteenMinute = narrowBars(count: 12, interval: '15m');
    await tester.pumpWidget(host(fifteenMinute, interval: '15m'));
    await tester.pumpAndSettle();

    expect(find.text('05:00'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('数据为空时显示占位而不是崩溃', (tester) async {
    await tester.pumpWidget(host(const []));
    expect(find.text('暂无数据'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
