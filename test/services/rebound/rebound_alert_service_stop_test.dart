import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/models/rebound_signal.dart';
import 'package:tomapp/providers/rebound_score_provider.dart';
import 'package:tomapp/services/binance_api_service.dart';
import 'package:tomapp/services/rebound/rebound_alert_service.dart';
import 'package:tomapp/services/rebound/rebound_detector.dart';
import 'package:tomapp/services/rebound/rebound_kline_stream_service.dart';
import 'package:tomapp/services/technical_indicators.dart';

ReboundSignal _signal() => ReboundSignal(
      symbol: 'BTCUSDT',
      timeframe: '15m',
      dropMagnitude: 2.5,
      recoveryRatio: 0.62,
      speed: 2,
      confluenceFilters: const {ConfluenceType.volumeConfirmation},
      score: 72,
      deadCatRiskScore: 40,
      entryPrice: 3100,
      swingLowPrice: 3000,
      swingHighPrice: 3200,
      dropStartIndex: 1,
      dropEndIndex: 5,
      recoveryEndIndex: 8,
      timestamp: DateTime.utc(2026, 12, 14, 8),
    );

void main() {
  // 页面切走再回来不该清空列表：
  // 旧行为 stop() 会 provider.clear() → 回来时列表为空、日志又从「第 0 轮」开始，
  // 用户要再等一整轮全市场扫描（40-50s）。现在 dispose 传 clearState: false。
  group('ReboundAlertService.stop(clearState:)', () {
    late ReboundScoreProvider provider;
    late ReboundAlertService service;

    setUp(() {
      provider = ReboundScoreProvider();
      service = ReboundAlertService(
        streamService: ReboundKlineStreamService(BinanceApiService()),
        detector: ReboundDetector(TechnicalIndicators()),
        provider: provider,
      );
      provider.upsertBatch({
        'BTCUSDT': {'15m': _signal()},
      });
    });

    test('clearState: false → 保留 provider 信号（页面切走再回来列表还在）', () async {
      expect(provider.getSignalsForTimeframe('15m'), isNotEmpty);

      await service.stop(clearState: false);

      final kept = provider.getSignalsForTimeframe('15m');
      expect(kept, isNotEmpty);
      expect(kept.first.symbol, 'BTCUSDT');
    });

    test('默认 clearState: true → 清空 provider（应用级关闭仍要干净状态）', () async {
      await service.stop();

      expect(provider.getSignalsForTimeframe('15m'), isEmpty);
    });
  });
}
