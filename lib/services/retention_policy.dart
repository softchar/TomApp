/// 本地历史数据的保留策略（纯函数，零 I/O）。
///
/// 为什么需要它：`PumpHistory` 只有 `save` 没有裁剪，长期使用会单调增长。
/// 清理动作本身很便宜（`triggerTime` 上有索引），但不能每次插入都做——
/// 所以用「墙钟间隔」决定该不该清，而不是用定时器的 tick 计数
/// （后台服务重启会重置 tick，墙钟才能保证「一天最多一次」）。
class RetentionPolicy {
  /// 默认间隔：一天一次。
  static const Duration defaultInterval = Duration(hours: 24);

  /// 现在是否该执行清理。
  ///
  /// - [lastPruneAt] 为 null → 该清（首次启动、或服务刚重启）；
  /// - 距上次 ≥ [interval] → 该清（恰好相等也算，边界包含）；
  /// - [lastPruneAt] 在未来（用户改了系统时间）→ 不清，避免每轮都做无用 DELETE。
  static bool isDue(
    DateTime? lastPruneAt,
    DateTime now, {
    Duration interval = defaultInterval,
  }) {
    if (lastPruneAt == null) return true;
    final elapsed = now.difference(lastPruneAt);
    if (elapsed.isNegative) return false;
    return elapsed >= interval;
  }
}
