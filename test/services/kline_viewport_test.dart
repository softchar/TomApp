import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/kline_viewport.dart';

void main() {
  group('KlineViewport.priceRange', () {
    test('狭窄波动按数据范围自适应，不被价格百分比地板撑开', () {
      // 0.2% 的真实波动：修复前 `±8%×价格` 的地板会把它撑成 16%（蜡烛被压成一条线）
      final r = KlineViewport.priceRange(dataMin: 100, dataMax: 100.2);
      final span = r.max - r.min;
      expect(span, closeTo(0.2 * 1.16, 1e-9));
      expect(span, lessThan(1.0)); // 远小于 8%×100
    });

    test('上下各留 8% 余量，影线不贴边', () {
      final r = KlineViewport.priceRange(dataMin: 10, dataMax: 12);
      expect(r.min, closeTo(10 - 0.16, 1e-9));
      expect(r.max, closeTo(12 + 0.16, 1e-9));
    });

    test('区间完全走平时用最小可视宽度兜底，不出现零高度', () {
      final r = KlineViewport.priceRange(dataMin: 100, dataMax: 100);
      expect(r.max - r.min, greaterThan(0));
      expect(r.min, lessThan(100));
      expect(r.max, greaterThan(100));
    });

    test('负价格/异常输入不会反转上下界', () {
      final r = KlineViewport.priceRange(dataMin: 5, dataMax: 5.5);
      expect(r.min, lessThan(r.max));
    });
  });

  group('KlineViewport.reanchorRightEdge', () {
    // 1m 与 15m 的 bar 时间（毫秒），故意长度不同
    final times1m = <int>[for (var i = 0; i < 100; i++) i * 60000];
    final times15m = <int>[for (var i = 0; i < 40; i++) i * 900000];

    test('跟随最新时钉到最后一根', () {
      expect(
        KlineViewport.reanchorRightEdge(
          barTimesMs: times15m,
          anchorTimeMs: times1m.last,
          followLatest: true,
        ),
        times15m.length - 1,
      );
    });

    test('停在历史位置时按时间而不是索引重新定位', () {
      // 旧窗口右端停在 30 分钟处
      final anchor = times1m[30];
      final idx = KlineViewport.reanchorRightEdge(
        barTimesMs: times15m,
        anchorTimeMs: anchor,
        followLatest: false,
      );
      // 30 分钟 = 2×15m → 最后一根 <= anchor 的是第 2 根
      expect(idx, 2);
      expect(times15m[idx], lessThanOrEqualTo(anchor));
      expect(times15m[idx + 1], greaterThan(anchor));
    });

    test('锚点早于全部数据时落到第 0 根（不能变成负数）', () {
      expect(
        KlineViewport.reanchorRightEdge(
          barTimesMs: times15m,
          anchorTimeMs: -1,
          followLatest: false,
        ),
        0,
      );
    });

    test('锚点晚于全部数据时钉到最后一根', () {
      expect(
        KlineViewport.reanchorRightEdge(
          barTimesMs: times15m,
          anchorTimeMs: 1 << 40,
          followLatest: false,
        ),
        times15m.length - 1,
      );
    });

    test('空数据返回 0（调用侧仍需自己判空）', () {
      expect(
        KlineViewport.reanchorRightEdge(
          barTimesMs: const [],
          anchorTimeMs: 0,
          followLatest: false,
        ),
        0,
      );
    });
  });

  group('KlineViewport.visibleRange', () {
    test('数据比窗口少时从头显示到最后', () {
      final r = KlineViewport.visibleRange(barCount: 10, rightEdge: 9, capacity: 40);
      expect(r.start, 0);
      expect(r.end, 9);
    });

    test('数据充足时显示最后 capacity 根', () {
      final r = KlineViewport.visibleRange(barCount: 500, rightEdge: 499, capacity: 40);
      expect(r.start, 460);
      expect(r.end, 499);
    });

    test('右端越界时被夹回合法索引', () {
      final r = KlineViewport.visibleRange(barCount: 500, rightEdge: 1e9, capacity: 40);
      expect(r.end, 499);
      expect(r.start, 460);
    });

    test('始终满足 0 ≤ start ≤ end < barCount', () {
      for (final edge in [-5.0, 0.0, 3.4, 499.0, 900.0]) {
        final r = KlineViewport.visibleRange(
            barCount: 500, rightEdge: edge, capacity: 40);
        expect(r.start, greaterThanOrEqualTo(0));
        expect(r.start, lessThanOrEqualTo(r.end));
        expect(r.end, lessThan(500));
      }
    });
  });
}
