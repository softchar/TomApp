import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_notification_service.dart';

/// **仅 debug 可用**：用真实历史事件（PIEVERSEUSDT 2026-11-22 08:00 UTC）
/// 的数字弹一条样例通知，用来在设备上验证文案/位数格式/渠道声音。
///
/// 数字取自 `research/pump-rule-final.md` 第 7.1 节的格式示例：
/// entry 4.3115 / stop 3.5785 / target 4.7858，
/// move +12.91% / vr 6.65 / prior20 +8.24% / liq 0.62 亿。
///
/// 不参与任何真实判定流程；只在 `kDebugMode` 下被调用。
class RuleRDebugSample {
  const RuleRDebugSample._();

  static const String symbol = 'PIEVERSEUSDT';

  /// 事件根：2026-11-22 08:00 UTC 开盘、12:00 UTC 收盘。
  static final DateTime barOpenTimeUtc = DateTime.utc(2026, 11, 22, 8);
  static final DateTime barCloseTimeUtc = DateTime.utc(2026, 11, 22, 12);

  static RuleRObservation observation({DateTime? pushedAt, double tickSize = 0.0001}) {
    return RuleRObservation(
      symbol: symbol,
      barOpenTimeUtc: barOpenTimeUtc,
      barCloseTimeUtc: barCloseTimeUtc,
      entry: 4.3115,
      stop: 3.5785,
      target: 4.7858,
      movePct: 12.91,
      volRatio: 6.65,
      prior20Pct: 8.24,
      liqUsdt: 62000000, // 0.62 亿
      pushedAt: pushedAt ?? DateTime.now().toUtc(),
      tickSize: tickSize,
    );
  }

  /// 弹一条样例通知。
  static Future<void> push({RuleRNotifier? notifier}) async {
    final service = notifier ?? RuleRNotificationService();
    await service.push(observation());
  }
}
