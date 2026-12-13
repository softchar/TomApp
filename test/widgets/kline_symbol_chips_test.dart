import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/widgets/kline_symbol_chips.dart';

const _chips = ['POWERUSDT', 'ICNTUSDT', 'FIGHTUSDT'];

Widget host({
  String? selected,
  ValueChanged<String>? onSelect,
}) {
  return MaterialApp(
    home: Scaffold(
      body: KlineSymbolChips(
        symbols: _chips,
        selectedSymbol: selected,
        onSelect: onSelect ?? (_) {},
      ),
    ),
  );
}

bool selectedOf(WidgetTester tester, String fullSymbol) {
  return tester
      .widget<KlineSymbolChip>(find.byKey(ValueKey('kline-chip-$fullSymbol')))
      .isSelected;
}

void main() {
  testWidgets('只有选中的合约高亮', (tester) async {
    await tester.pumpWidget(host(selected: 'ICNTUSDT'));

    expect(selectedOf(tester, 'ICNTUSDT'), isTrue);
    expect(selectedOf(tester, 'POWERUSDT'), isFalse);
    expect(selectedOf(tester, 'FIGHTUSDT'), isFalse);
  });

  testWidgets('切换选中合约后高亮跟着走（本次 bug 的回归）', (tester) async {
    await tester.pumpWidget(host(selected: 'POWERUSDT'));
    expect(selectedOf(tester, 'POWERUSDT'), isTrue);

    // 模拟 provider 换了 symbol → 父级用新的 selectedSymbol 重建
    await tester.pumpWidget(host(selected: 'FIGHTUSDT'));

    expect(selectedOf(tester, 'FIGHTUSDT'), isTrue);
    expect(selectedOf(tester, 'POWERUSDT'), isFalse);
  });

  testWidgets('没有选中项时全部不高亮（不误判第一个）', (tester) async {
    await tester.pumpWidget(host(selected: null));
    for (final s in _chips) {
      expect(selectedOf(tester, s), isFalse, reason: s);
    }
  });

  testWidgets('点击回调带上完整合约名（含 USDT）', (tester) async {
    String? tapped;
    await tester.pumpWidget(host(selected: 'POWERUSDT', onSelect: (s) => tapped = s));

    await tester.tap(find.byKey(const ValueKey('kline-chip-FIGHTUSDT')));
    await tester.pump();

    expect(tapped, 'FIGHTUSDT');
  });

  testWidgets('合约名去掉 USDT 展示，但 key/回调保留全名', (tester) async {
    await tester.pumpWidget(host(selected: 'POWERUSDT'));

    expect(find.text('POWER'), findsOneWidget);
    expect(find.text('POWERUSDT'), findsNothing);
    expect(find.byKey(const ValueKey('kline-chip-POWERUSDT')), findsOneWidget);
  });

  testWidgets('标签可点高度 ≥ 40（触达体验，防止以后又被压小）', (tester) async {
    await tester.pumpWidget(host(selected: 'POWERUSDT'));

    final size =
        tester.getSize(find.byKey(const ValueKey('kline-chip-POWERUSDT')));
    expect(size.height, greaterThanOrEqualTo(40));
  });
}
