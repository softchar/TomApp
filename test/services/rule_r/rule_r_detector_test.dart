import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_detector.dart';

import 'rule_r_fixtures.dart';

/// 规则 R 判定函数单测（纯函数、假数据、不依赖网络）。
///
/// 覆盖：正常触发 / move 不足 / vr 不足 / prior20 <5% / prior20 ≥20% /
/// 大票被排除 / 24h 冷却 / 16–24 UTC 窗口剔除 / 只用已收盘 K 线 / 数据不足。
void main() {
  // 事件根：2026-11-22 08:00 UTC 开盘（12:00 UTC 收盘，北京 16:00–20:00）
  final tailOpen = DateTime.utc(2026, 11, 22, 8);
  final eventCloseTime = tailOpen.add(const Duration(hours: 4));
  final now = eventCloseTime.add(const Duration(seconds: 90));

  RuleRDecision evaluate(
    List<RuleRBar> bars, {
    DateTime? nowUtc,
    DateTime? lastAlertUtc,
    RuleRParams params = const RuleRParams(),
  }) {
    return RuleRDetector(params: params).evaluate(
      symbol: 'TESTUSDT',
      bars: bars,
      nowUtc: nowUtc ?? now,
      lastAlertUtc: lastAlertUtc,
    );
  }

  group('规则 R 判定', () {
    test('正常触发：move/vr/prior20/liq 全部达标 → triggered，数值正确', () {
      final d = evaluate(barSeries(tailBarOpenUtc: tailOpen));

      expect(d.triggered, isTrue, reason: d.rejectReason);
      expect(d.rejectReason, isNull);
      expect(d.symbol, 'TESTUSDT');
      expect(d.barOpenTimeUtc, tailOpen);
      expect(d.barCloseTimeUtc, eventCloseTime);
      expect(d.entry, closeTo(121.9, 1e-9));
      expect(d.move! * 100, closeTo(12.87, 0.01));
      expect(d.volRatio, closeTo(6.0, 1e-9));
      expect(d.prior20! * 100, closeTo(8.0, 1e-9));
      expect(d.liqUsdt, closeTo(62000000, 1.0));
      // 止损 / 目标按 −17% / +11% 计算
      expect(d.stopPrice, closeTo(121.9 * 0.83, 1e-9));
      expect(d.targetPrice, closeTo(121.9 * 1.11, 1e-9));
    });

    test('move 不足：4h 只涨 5% → 拒绝（move 不足）', () {
      final d = evaluate(
        barSeries(tailBarOpenUtc: tailOpen, eventClose: 108 * 1.05),
      );
      expect(d.triggered, isFalse);
      expect(d.rejectReason, RuleRRejectReason.moveTooSmall);
      expect(d.move! * 100, closeTo(5.0, 1e-6));
    });

    test('move 边界：恰好 8% 触发，7.99% 不触发', () {
      final exactly = evaluate(
        barSeries(tailBarOpenUtc: tailOpen, eventClose: 108 * 1.08),
      );
      expect(exactly.triggered, isTrue, reason: exactly.rejectReason);

      final below = evaluate(
        barSeries(tailBarOpenUtc: tailOpen, eventClose: 108 * 1.0799),
      );
      expect(below.triggered, isFalse);
      expect(below.rejectReason, RuleRRejectReason.moveTooSmall);
    });

    test('vr 不足：量比 1.5 → 拒绝（vr 不足）', () {
      final d = evaluate(
        barSeries(tailBarOpenUtc: tailOpen, eventVolume: 150),
      );
      expect(d.triggered, isFalse);
      expect(d.rejectReason, RuleRRejectReason.volumeTooLow);
      expect(d.volRatio, closeTo(1.5, 1e-9));
    });

    test('vr 边界：恰好 3 倍量触发，2.99 倍不触发', () {
      final exactly = evaluate(
        barSeries(tailBarOpenUtc: tailOpen, eventVolume: 300),
      );
      expect(exactly.triggered, isTrue, reason: exactly.rejectReason);

      final below = evaluate(
        barSeries(tailBarOpenUtc: tailOpen, eventVolume: 299),
      );
      expect(below.triggered, isFalse);
      expect(below.rejectReason, RuleRRejectReason.volumeTooLow);
    });

    test('prior20 < 5%：前 20 根只涨 3% → 拒绝', () {
      // prevClose/anchorClose − 1 = 3%
      final d = evaluate(
        barSeries(
          tailBarOpenUtc: tailOpen,
          anchorClose: 100,
          prevClose: 103,
          eventClose: 103 * 1.1291,
        ),
      );
      expect(d.triggered, isFalse);
      expect(d.rejectReason, RuleRRejectReason.prior20TooLow);
      expect(d.prior20! * 100, closeTo(3.0, 1e-6));
    });

    test('prior20 ≥ 20%：前 20 根涨 22% → 拒绝（全表最差的一格）', () {
      final d = evaluate(
        barSeries(
          tailBarOpenUtc: tailOpen,
          anchorClose: 100,
          prevClose: 122,
          eventClose: 122 * 1.1291,
        ),
      );
      expect(d.triggered, isFalse);
      expect(d.rejectReason, RuleRRejectReason.prior20TooHigh);
      expect(d.prior20! * 100, closeTo(22.0, 1e-6));
    });

    test('prior20 = 20.0% 必须被排除（上界是开区间）', () {
      final d = evaluate(
        barSeries(
          tailBarOpenUtc: tailOpen,
          anchorClose: 100,
          prevClose: 120,
          eventClose: 120 * 1.1291,
        ),
      );
      expect(d.triggered, isFalse);
      expect(d.rejectReason, RuleRRejectReason.prior20TooHigh);
    });

    test('大票被排除：前 30 天日均成交额 ≥ 5 亿 → 拒绝', () {
      final d = evaluate(
        barSeries(tailBarOpenUtc: tailOpen, liqTarget: 500000000),
      );
      expect(d.triggered, isFalse);
      expect(d.rejectReason, RuleRRejectReason.tooLiquid);
      expect(d.liqUsdt, closeTo(500000000, 1.0));
    });

    test('大票边界：4.99 亿（略低于 5 亿）仍触发', () {
      final d = evaluate(
        barSeries(tailBarOpenUtc: tailOpen, liqTarget: 499000000),
      );
      expect(d.triggered, isTrue, reason: d.rejectReason);
    });

    test('24h 冷却：1 小时前推过 → 拒绝；25 小时前推过 → 触发', () {
      final cooling = evaluate(
        barSeries(tailBarOpenUtc: tailOpen),
        lastAlertUtc: now.subtract(const Duration(hours: 1)),
      );
      expect(cooling.triggered, isFalse);
      expect(cooling.rejectReason, RuleRRejectReason.cooldown);

      final expired = evaluate(
        barSeries(tailBarOpenUtc: tailOpen),
        lastAlertUtc: now.subtract(const Duration(hours: 25)),
      );
      expect(expired.triggered, isTrue, reason: expired.rejectReason);
    });

    test('16–24 UTC 窗口剔除：事件根 open 在 16:00 / 20:00 UTC → 拒绝', () {
      for (final hour in [16, 20]) {
        final open = DateTime.utc(2026, 11, 22, hour);
        final closeTime = open.add(const Duration(hours: 4));
        final d = evaluate(
          barSeries(tailBarOpenUtc: open),
          nowUtc: closeTime.add(const Duration(seconds: 90)),
        );
        expect(d.triggered, isFalse, reason: 'UTC $hour 点那根本应被剔除');
        expect(d.rejectReason, RuleRRejectReason.excludedWindow);
      }
    });

    test('16–24 UTC 之外的 4h 根（00/04/08/12）正常触发', () {
      for (final hour in [0, 4, 8, 12]) {
        final open = DateTime.utc(2026, 11, 22, hour);
        final closeTime = open.add(const Duration(hours: 4));
        final d = evaluate(
          barSeries(tailBarOpenUtc: open),
          nowUtc: closeTime.add(const Duration(seconds: 90)),
        );
        expect(d.triggered, isTrue,
            reason: 'UTC $hour 点应触发：${d.rejectReason}');
      }
    });

    test('只用已收盘 K 线：正在走的那根（涨幅 +50%、巨量）不能参与判定', () {
      final bars = barSeries(tailBarOpenUtc: tailOpen, eventClose: 108 * 1.02)
        ..add(formingBar(tailBarOpenUtc: tailOpen, close: 108 * 1.02 * 1.5));

      final d = evaluate(bars);
      // 判定仍然落在「已收盘的事件根」上，且事件根涨幅只有 2% → 不触发
      expect(d.triggered, isFalse);
      expect(d.rejectReason, RuleRRejectReason.moveTooSmall);
      expect(d.barOpenTimeUtc, tailOpen);
      expect(d.move! * 100, closeTo(2.0, 1e-6));
    });

    test('只用已收盘 K 线：未收盘那根存在时，触发的仍是最后一根已收盘 K 线', () {
      final nextOpen = tailOpen.add(const Duration(hours: 4));
      final bars = barSeries(tailBarOpenUtc: tailOpen)
        ..add(formingBar(tailBarOpenUtc: tailOpen, close: 500));

      // now 落在事件根收盘后 90s（未收盘那根正在走）
      final d = evaluate(bars);
      expect(d.triggered, isTrue, reason: d.rejectReason);
      expect(d.barOpenTimeUtc, tailOpen, reason: '事件根必须是已收盘的那根');
      expect(d.entry, closeTo(121.9, 1e-9));
      // 未收盘那根要到 16:00 UTC 才收盘，判定时刻还在走
      expect(nextOpen.add(const Duration(hours: 4)).isAfter(now), isTrue);
    });

    test('数据不足：已收盘 K 线 < 22 根 → 拒绝（不是误判触发）', () {
      final bars = barSeries(tailBarOpenUtc: tailOpen, closedCount: 10);
      final d = evaluate(bars);
      expect(d.triggered, isFalse);
      expect(d.rejectReason, RuleRRejectReason.notEnoughBars);
    });

    test('liq 用事件根之前的 30 天窗口，事件根本身不参与', () {
      // 事件根给一个巨大的 quoteVolume，不应抬高 liq
      final bars = barSeries(tailBarOpenUtc: tailOpen, liqTarget: 100000000);
      bars[21] = RuleRBar(
        openTimeUtc: bars[21].openTimeUtc,
        close: bars[21].close,
        volume: bars[21].volume,
        quoteVolume: 1e12,
      );
      final d = evaluate(bars);
      expect(d.liqUsdt, closeTo(100000000, 1.0),
          reason: '事件根的成交额不能算进「前 30 天」');
    });
  });

  group('提示：不写交易字段', () {
    test('RuleRDecision 只有观察所需字段（无方向/仓位/下单）', () {
      final d = evaluate(barSeries(tailBarOpenUtc: tailOpen));
      expect(d.triggered, isTrue);
      // 存在的价格字段只有 entry / stop / target（参考值，不是订单）
      expect(d.entry, isNotNull);
      expect(d.stopPrice, greaterThan(0));
      expect(d.targetPrice, greaterThan(0));
    });
  });

  group('closedMove（第一道：只用已收盘那根的收盘价）', () {
    const detector = RuleRDetector();

    test('返回事件根 / 上一根收盘 - 1（与 evaluate 的 move 一致）', () {
      final bars = barSeries(tailBarOpenUtc: tailOpen);
      final move = detector.closedMove(
        bars: bars,
        barOpenUtc: tailOpen,
        nowUtc: now,
      );
      expect(move, closeTo(121.9 / 108 - 1, 1e-12));
    });

    test('未收盘根不参与（哪怕它涨到 200）', () {
      final bars = barSeries(
        tailBarOpenUtc: tailOpen,
        prevClose: 100,
        eventClose: 101,
        anchorClose: 100,
      )
        ..add(formingBar(tailBarOpenUtc: tailOpen, close: 200));
      final move = detector.closedMove(
        bars: bars,
        barOpenUtc: tailOpen,
        nowUtc: now,
      );
      expect(move, closeTo(0.01, 1e-12));
    });

    test('数据不足 / 找不到事件根 → null（调用方必须当「不确定」而非「不通过」）', () {
      expect(
        detector.closedMove(bars: const [], barOpenUtc: tailOpen, nowUtc: now),
        isNull,
      );
      // 只有一根已收盘
      final single = barSeries(tailBarOpenUtc: tailOpen, closedCount: 1);
      expect(
        detector.closedMove(bars: single, barOpenUtc: tailOpen, nowUtc: now),
        isNull,
      );
      // 事件根不在序列里（barOpenUtc 传了一个未来时刻）
      expect(
        detector.closedMove(
          bars: barSeries(tailBarOpenUtc: tailOpen),
          barOpenUtc: tailOpen.add(const Duration(hours: 4)),
          nowUtc: now,
        ),
        isNull,
      );
    });

    test('事件根是最新一根、序列里没有未收盘根时也能算', () {
      // 恰好在新根刚开、还没出现未收盘根的时刻：bars = [.., 上一根, 事件根]
      final bars = barSeries(tailBarOpenUtc: tailOpen);
      final move = detector.closedMove(
        bars: bars,
        barOpenUtc: tailOpen,
        nowUtc: tailOpen.add(const Duration(hours: 4, seconds: 1)),
      );
      expect(move, isNotNull);
      expect(move! * 100, closeTo(12.87, 0.01));
    });
  });
}
