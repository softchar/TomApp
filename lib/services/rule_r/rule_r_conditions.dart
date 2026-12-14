import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_message.dart';

/// 一项「运行条件」的严重程度。
enum RuleRConditionLevel {
  /// 正常（绿）。
  ok,

  /// 有风险但还能跑（橙）。
  warn,

  /// 阻塞（红）：现在这条链路大概率跑不了。
  bad,

  /// 还测不出来（灰，例如通道不可用 / 从没扫过）。
  unknown,
}

/// 「运行状态」里的一行：标题 + 结论 + 详细说明 + 严重程度。
class RuleRConditionItem {
  /// 稳定 key：`alarm` / `battery` / `network` / `lastScan`。
  final String key;

  final String title;
  final String detail;
  final RuleRConditionLevel level;

  const RuleRConditionItem({
    required this.key,
    required this.title,
    required this.detail,
    required this.level,
  });

  bool get isBlocking => level == RuleRConditionLevel.bad;

  @override
  String toString() => 'RuleRConditionItem($key, ${level.name}, $detail)';
}

/// [RuleRConditions.evaluate] 的输入（全部来自已有的 store / 闹钟 status）。
class RuleRConditionInput {
  /// 是否拿到「精确闹钟」权限；`null` = 查不到（非 Android / 通道不可用）。
  final bool? canExact;

  /// 是否已在电池优化白名单（`isIgnoringBatteryOptimizations`）；`null` = 未知。
  final bool? batteryIgnoring;

  /// 最近一次扫描的摘要；`null` = 从没扫过。
  final RuleRLastScan? lastScan;

  /// 连续失败次数（`rule_r_network_fail_streak`）。
  final int networkFailStreak;

  /// 当前时刻（UTC），用于算「多久之前」。
  final DateTime nowUtc;

  const RuleRConditionInput({
    required this.canExact,
    required this.batteryIgnoring,
    required this.lastScan,
    required this.nowUtc,
    this.networkFailStreak = 0,
  });
}

/// 把四项运行条件判定成可展示的文案 + 严重程度。
///
/// 纯函数（不发请求、不读 store）：调用方把 store / 闹钟 status 里的值塞进
/// [RuleRConditionInput]，这里只做判断 —— 方便单测覆盖「全绿 / 单项红 / 全红 /
/// 从未扫描过」这些组合。
class RuleRConditions {
  const RuleRConditions._();

  /// 顺序固定：闹钟 → 电池 → 网络 → 上次扫描（UI 直接按顺序渲染）。
  static List<RuleRConditionItem> evaluate(RuleRConditionInput input) {
    return [
      _alarm(input),
      _battery(input),
      _network(input),
      _lastScan(input),
    ];
  }

  // ── 1. 精确闹钟权限 ────────────────────────────────────
  static RuleRConditionItem _alarm(RuleRConditionInput input) {
    final canExact = input.canExact;
    if (canExact == null) {
      return const RuleRConditionItem(
        key: 'alarm',
        title: '精确闹钟权限',
        detail: '查不到（非 Android 或原生通道不可用）',
        level: RuleRConditionLevel.unknown,
      );
    }
    if (canExact) {
      return const RuleRConditionItem(
        key: 'alarm',
        title: '精确闹钟权限',
        detail: '已授予 · 收盘后 90 秒准点唤醒',
        level: RuleRConditionLevel.ok,
      );
    }
    return const RuleRConditionItem(
      key: 'alarm',
      title: '精确闹钟权限',
      detail: '未授权 · 最多晚 ≈4 分钟且可能扫不了（系统不给精确闹钟的广播起前台服务）',
      level: RuleRConditionLevel.bad,
    );
  }

  // ── 2. 电池优化白名单 ──────────────────────────────────
  static RuleRConditionItem _battery(RuleRConditionInput input) {
    final ignoring = input.batteryIgnoring;
    if (ignoring == null) {
      return const RuleRConditionItem(
        key: 'battery',
        title: '电池优化',
        detail: '查不到（原生通道不可用）',
        level: RuleRConditionLevel.unknown,
      );
    }
    if (ignoring) {
      return const RuleRConditionItem(
        key: 'battery',
        title: '电池优化',
        detail: '已在白名单 · Doze 不会把它当作可随时收走的进程',
        level: RuleRConditionLevel.ok,
      );
    }
    return const RuleRConditionItem(
      key: 'battery',
      title: '电池优化',
      detail: '未在白名单 · 系统可能在空闲时收走进程（有闹钟兜底，但补扫会变慢）',
      level: RuleRConditionLevel.warn,
    );
  }

  // ── 3. 网络 ────────────────────────────────────────────
  static RuleRConditionItem _network(RuleRConditionInput input) {
    final scan = input.lastScan;
    final lastOk = scan?.lastSuccessAtUtc;
    final lastOkText = lastOk == null
        ? '还没有成功记录'
        : '上次成功 ${RuleRMessage.formatEventTimeUtc8(lastOk)}（UTC+8）';

    if (scan == null) {
      return RuleRConditionItem(
        key: 'network',
        title: '网络',
        detail: '还没扫描过 · $lastOkText',
        level: RuleRConditionLevel.unknown,
      );
    }
    if (input.networkFailStreak >= 2 || scan.networkDown) {
      return RuleRConditionItem(
        key: 'network',
        title: '网络',
        detail: '不可用 · 连续失败 ${input.networkFailStreak.clamp(1, 99)} 次，'
            '请确认代理已开启并把 TomApp 纳入代理范围；$lastOkText',
        level: RuleRConditionLevel.bad,
      );
    }
    // 从没成功拿到过数据（例如只跑到了剔除窗口、或第一次请求就失败）：
    // 不能报「正常」—— 那会给人「网络没问题」的错觉。
    if (scan.lastSuccessAtUtc == null) {
      return RuleRConditionItem(
        key: 'network',
        title: '网络',
        detail: '还没成功拿到过数据 · 最近一次扫描没有成功请求',
        level: RuleRConditionLevel.unknown,
      );
    }
    return RuleRConditionItem(
      key: 'network',
      title: '网络',
      detail: '正常 · $lastOkText',
      level: RuleRConditionLevel.ok,
    );
  }

  // ── 4. 上次扫描 ────────────────────────────────────────
  static RuleRConditionItem _lastScan(RuleRConditionInput input) {
    final scan = input.lastScan;
    if (scan == null) {
      return const RuleRConditionItem(
        key: 'lastScan',
        title: '上次扫描',
        detail: '还没扫描过（装好后第一次到点或点「立即自检」才有记录）',
        level: RuleRConditionLevel.unknown,
      );
    }

    final ago = input.nowUtc.toUtc().difference(scan.atUtc.toUtc());
    final agoText = _agoText(ago);
    final kind = scan.wasAlarmWake
        ? (scan.isBoundary ? '边界' : '闹钟重试')
        : 'App 内 tick';

    if (scan.phase == 'skip-window') {
      return RuleRConditionItem(
        key: 'lastScan',
        title: '上次扫描',
        detail: '$kind · ${RuleRMessage.formatEventTimeUtc8(scan.barOpenTimeUtc)} '
            '那根在剔除窗口，未评估 · $agoText',
        level: RuleRConditionLevel.ok,
      );
    }

    final status = scan.completed ? '完成' : '未完成（队列保留，会继续）';
    final counters = '检查 ${scan.symbolsChecked}/${scan.symbolsTotal}，'
        '候选 ${scan.candidates}，推送 ${scan.pushed}，失败 ${scan.failed}，'
        '请求 ${scan.requests}';

    return RuleRConditionItem(
      key: 'lastScan',
      title: '上次扫描',
      detail: '${RuleRMessage.formatEventTimeUtc8(scan.barOpenTimeUtc)} · '
          '$kind · $status · $agoText\n$counters',
      level: scan.failed > 0
          ? RuleRConditionLevel.warn
          : (scan.networkDown
              ? RuleRConditionLevel.bad
              : RuleRConditionLevel.ok),
    );
  }

  static String _agoText(Duration ago) {
    if (ago.isNegative) return '刚刚';
    if (ago.inMinutes < 1) return '${ago.inSeconds} 秒前';
    if (ago.inHours < 1) return '${ago.inMinutes} 分钟前';
    if (ago.inDays < 1) {
      final h = ago.inHours;
      final m = ago.inMinutes % 60;
      return m == 0 ? '$h 小时前' : '$h 小时 $m 分钟前';
    }
    return '${ago.inDays} 天前';
  }
}
