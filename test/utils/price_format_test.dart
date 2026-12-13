import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/utils/price_format.dart';

void main() {
  group('PriceFormatter.decimalsFor', () {
    test('优先用 tickSize 决定小数位', () {
      expect(PriceFormatter.decimalsFor(0.0001, 4.3115), 4);
      expect(PriceFormatter.decimalsFor(0.01, 4.3115), 2);
      expect(PriceFormatter.decimalsFor(1, 62345.6), 0);
    });

    test('tickSize 用科学计数法量级也不出错（1e-8）', () {
      expect(PriceFormatter.decimalsFor(1e-8, 0.00001234), 8);
    });

    test('tickSize 未知时按价格量级兜底', () {
      expect(PriceFormatter.decimalsFor(0, 62345.6), 2);
      expect(PriceFormatter.decimalsFor(0, 42.5), 3);
      expect(PriceFormatter.decimalsFor(0, 4.3115), 4);
      expect(PriceFormatter.decimalsFor(0, 0.42), 6);
      expect(PriceFormatter.decimalsFor(0, 0.00001234), 8);
    });
  });

  group('PriceFormatter.format', () {
    test('小价币不会显示成 0.00（旧实现的核心 bug）', () {
      final s = PriceFormatter.format(0.00001234);
      expect(s, isNot('0.00'));
      expect(double.parse(s), closeTo(0.00001234, 1e-12));
    });

    test('大价币不会拖一串小数', () {
      expect(PriceFormatter.format(62345.6789), '62345.68');
    });

    test('有 tickSize 时按 tick 精度输出', () {
      expect(PriceFormatter.format(4.3115, tickSize: 0.0001), '4.3115');
      expect(PriceFormatter.format(4.3115, tickSize: 0.01), '4.31');
      expect(PriceFormatter.format(62345.6, tickSize: 1), '62346');
    });
  });
}
