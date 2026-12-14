import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tomapp/models/rule_r_observation.dart';

/// 规则 R 的本地持久化（只用 shared_preferences，不新建数据库）。
///
/// 存储四类状态：
/// 1. `rule_r_last_scanned_bar`：上次已扫过的 4h 根（开盘时间，毫秒），
///    用于「按 4h 边界判断是否该扫」以及「重启后补扫一次」。
/// 2. `rule_r_cooldowns`：合约 → 上次推送时间（毫秒），实现 24h 冷却。
/// 3. `rule_r_paper_records`：纸面记录 JSON 数组（只存不显示，供以后复核）。
/// 4. `rule_r_snapshot_v1`：4h 边界时的全市场 lastPrice 快照，用作下一次
///    扫描的粗筛基准（见 [RuleRSnapshot]）；冷启动缺失时降级为 24h 低点超集。
/// 5. `rule_r_exchange_info_v1`：exchangeInfo 的 tickSize/pricePrecision 缓存
///    （每天刷新一次，避免每次扫描都多打一个请求）。
class RuleRStore {
  static const String keyLastScannedBar = 'rule_r_last_scanned_bar';
  static const String keyCooldowns = 'rule_r_cooldowns';
  static const String keyPaperRecords = 'rule_r_paper_records';
  static const String keySnapshot = 'rule_r_snapshot_v1';
  static const String keyExchangeInfo = 'rule_r_exchange_info_v1';

  /// 待评队列（本根 4h 还没评完的合约/候选，跨 tick 继续）。
  ///
  /// v2 起是**两阶段**结构（`pendingSymbols` 做第一道、`remaining` 做完整评估），
  /// 与 v1（只有 `remaining`，基于 live 价的粗筛结果）不兼容，故换 key，
  /// 旧数据被 `readPendingQueue` 直接忽略（等价于「本根重扫一次」）。
  static const String keyPendingQueue = 'rule_r_pending_queue_v2';

  /// 闹钟唤醒标记：原生 `RuleRAlarmReceiver` 在拉起服务前写入（毫秒时间戳）。
  /// 原生写的是 `flutter.rule_r_alarm_wake_at`，shared_preferences 会把 `flutter.`
  /// 前缀剥掉，所以这里看到的就是同名 key。
  static const String keyAlarmWakeAt = 'rule_r_alarm_wake_at';

  /// 唤醒类型：`boundary` / `retry`（原生写）。
  static const String keyAlarmWakeKind = 'rule_r_alarm_wake_kind';

  /// 网络健康事件列表（`network_fail` / `network_ok`，只存不显示）。
  static const String keyNetworkEvents = 'rule_r_network_events';

  /// 连续失败扫描次数（>= 阈值才弹「暂停」）。
  static const String keyNetworkFailStreak = 'rule_r_network_fail_streak';

  /// UI isolate 是否在前台（闹钟驱动的扫描结束后据此决定要不要退出服务）。
  static const String keyUiForeground = 'rule_r_ui_foreground';

  /// 网络事件列表上限。
  static const int maxNetworkEvents = 200;

  /// 最近一次扫描的摘要（给「运行状态」小节）。
  static const String keyLastScan = 'rule_r_last_scan';

  /// 纸面记录上限（避免 shared_preferences 无界增长）。
  static const int maxPaperRecords = 1000;

  /// exchangeInfo 缓存有效期。
  static const Duration exchangeInfoTtl = Duration(days: 1);

  /// 冷却表上限（超过则丢弃最旧的记录）。
  static const int maxCooldownEntries = 800;

  final Future<SharedPreferences> Function() _prefsProvider;

  RuleRStore({Future<SharedPreferences> Function()? prefsProvider})
      : _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  Future<SharedPreferences> get _prefs => _prefsProvider();

  // ── 上次扫过的 4h 根 ────────────────────────────────────

  Future<DateTime?> readLastScannedBar() async {
    try {
      final prefs = await _prefs;
      final ms = prefs.getInt(keyLastScannedBar);
      if (ms == null) return null;
      return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    } catch (e) {
      debugPrint('[RuleR] 读取 lastScannedBar 失败: $e');
      return null;
    }
  }

  Future<void> writeLastScannedBar(DateTime barOpenTimeUtc) async {
    try {
      final prefs = await _prefs;
      await prefs.setInt(
        keyLastScannedBar,
        barOpenTimeUtc.toUtc().millisecondsSinceEpoch,
      );
    } catch (e) {
      debugPrint('[RuleR] 写入 lastScannedBar 失败: $e');
    }
  }

  // ── 24h 冷却 ──────────────────────────────────────────

  /// 读取全部冷却表（合约 → 上次推送时间）。
  Future<Map<String, DateTime>> readCooldowns() async {
    try {
      final prefs = await _prefs;
      final raw = prefs.getString(keyCooldowns);
      if (raw == null || raw.isEmpty) return {};
      final decoded = json.decode(raw);
      if (decoded is! Map) return {};
      final out = <String, DateTime>{};
      decoded.forEach((k, v) {
        final ms = (v as num?)?.toInt();
        if (k is String && ms != null) {
          out[k] = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
        }
      });
      return out;
    } catch (e) {
      debugPrint('[RuleR] 读取 cooldowns 失败: $e');
      return {};
    }
  }

  /// 记录某个合约的推送时间，并顺手清理已过冷却期的条目。
  Future<void> writeCooldown(
    String symbol,
    DateTime pushedAtUtc, {
    Duration cooldown = const Duration(hours: 24),
  }) async {
    try {
      final prefs = await _prefs;
      final map = <String, int>{};
      final existing = prefs.getString(keyCooldowns);
      if (existing != null && existing.isNotEmpty) {
        final decoded = json.decode(existing);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            final ms = (v as num?)?.toInt();
            if (k is String && ms != null) map[k] = ms;
          });
        }
      }
      map[symbol] = pushedAtUtc.toUtc().millisecondsSinceEpoch;

      // 清理过期条目（保留最近 maxCooldownEntries 条）
      final cutoff = pushedAtUtc
          .toUtc()
          .subtract(cooldown)
          .millisecondsSinceEpoch;
      map.removeWhere((_, ms) => ms < cutoff);
      if (map.length > maxCooldownEntries) {
        final sorted = map.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        map
          ..clear()
          ..addEntries(sorted.take(maxCooldownEntries));
      }

      await prefs.setString(keyCooldowns, json.encode(map));
    } catch (e) {
      debugPrint('[RuleR] 写入 cooldown 失败: $e');
    }
  }

  // ── 纸面记录 ──────────────────────────────────────────

  Future<List<RuleRObservation>> readPaperRecords() async {
    try {
      final prefs = await _prefs;
      final raw = prefs.getString(keyPaperRecords);
      if (raw == null || raw.isEmpty) return [];
      final decoded = json.decode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((m) => RuleRObservation.fromJson(Map<String, dynamic>.from(m)))
          .toList();
    } catch (e) {
      debugPrint('[RuleR] 读取纸面记录失败: $e');
      return [];
    }
  }

  /// 追加一条纸面记录（只存不显示）。
  Future<void> appendPaperRecord(RuleRObservation record) async {
    try {
      final prefs = await _prefs;
      final records = await readPaperRecords();
      records.add(record);
      final trimmed = records.length > maxPaperRecords
          ? records.sublist(records.length - maxPaperRecords)
          : records;
      await prefs.setString(
        keyPaperRecords,
        json.encode(trimmed.map((r) => r.toJson()).toList()),
      );
    } catch (e) {
      debugPrint('[RuleR] 写入纸面记录失败: $e');
    }
  }

  // ── 待评队列（跨 tick 继续评估，避免冷启动截断丢候选）──────────

  Future<RuleRPendingQueue?> readPendingQueue() async {
    try {
      final prefs = await _prefs;
      final raw = prefs.getString(keyPendingQueue);
      if (raw == null || raw.isEmpty) return null;
      final decoded = json.decode(raw);
      if (decoded is! Map) return null;
      return RuleRPendingQueue.fromJson(Map<String, dynamic>.from(decoded));
    } catch (e) {
      debugPrint('[RuleR] 读取待评队列失败: $e');
      return null;
    }
  }

  Future<void> writePendingQueue(RuleRPendingQueue queue) async {
    try {
      final prefs = await _prefs;
      await prefs.setString(keyPendingQueue, json.encode(queue.toJson()));
    } catch (e) {
      debugPrint('[RuleR] 写入待评队列失败: $e');
    }
  }

  Future<void> clearPendingQueue() async {
    try {
      final prefs = await _prefs;
      await prefs.remove(keyPendingQueue);
    } catch (e) {
      debugPrint('[RuleR] 清空待评队列失败: $e');
    }
  }

  // ── 闹钟唤醒标记（原生写、Dart 读）──────────────────────

  /// 原生闹钟把我们叫醒的时刻（null = 不是闹钟唤醒）。
  Future<DateTime?> readAlarmWakeAt() async {
    try {
      final prefs = await _prefs;
      final ms = prefs.getInt(keyAlarmWakeAt);
      if (ms == null) return null;
      return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    } catch (e) {
      debugPrint('[RuleR] 读取闹钟唤醒标记失败: $e');
      return null;
    }
  }

  Future<String?> readAlarmWakeKind() async {
    try {
      final prefs = await _prefs;
      return prefs.getString(keyAlarmWakeKind);
    } catch (e) {
      return null;
    }
  }

  Future<void> clearAlarmWake() async {
    try {
      final prefs = await _prefs;
      await prefs.remove(keyAlarmWakeAt);
      await prefs.remove(keyAlarmWakeKind);
    } catch (e) {
      debugPrint('[RuleR] 清除闹钟唤醒标记失败: $e');
    }
  }

  // ── 网络健康：连续失败计数 + 事件记录 ────────────────────

  Future<int> readNetworkFailStreak() async {
    try {
      final prefs = await _prefs;
      return prefs.getInt(keyNetworkFailStreak) ?? 0;
    } catch (e) {
      return 0;
    }
  }

  Future<void> writeNetworkFailStreak(int value) async {
    try {
      final prefs = await _prefs;
      if (value <= 0) {
        await prefs.remove(keyNetworkFailStreak);
      } else {
        await prefs.setInt(keyNetworkFailStreak, value);
      }
    } catch (e) {
      debugPrint('[RuleR] 写网络失败计数失败: $e');
    }
  }

  /// 追加一条网络事件（`network_fail` / `network_ok`），超出上限截断最旧的。
  Future<void> appendNetworkEvent(RuleRNetworkEvent event) async {
    try {
      final prefs = await _prefs;
      final raw = prefs.getString(keyNetworkEvents);
      final list = <Map<String, dynamic>>[];
      if (raw != null && raw.isNotEmpty) {
        final decoded = json.decode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) list.add(Map<String, dynamic>.from(item));
          }
        }
      }
      list.add(event.toJson());
      final trimmed = list.length > maxNetworkEvents
          ? list.sublist(list.length - maxNetworkEvents)
          : list;
      await prefs.setString(keyNetworkEvents, json.encode(trimmed));
    } catch (e) {
      debugPrint('[RuleR] 追加网络事件失败: $e');
    }
  }

  Future<List<RuleRNetworkEvent>> readNetworkEvents() async {
    try {
      final prefs = await _prefs;
      final raw = prefs.getString(keyNetworkEvents);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = json.decode(raw);
      if (decoded is! List) return const [];
      return [
        for (final item in decoded)
          if (item is Map)
            RuleRNetworkEvent.fromJson(Map<String, dynamic>.from(item)),
      ];
    } catch (e) {
      debugPrint('[RuleR] 读取网络事件失败: $e');
      return const [];
    }
  }

  // ── 最近一次扫描摘要（「运行状态」小节用）───────────────

  Future<RuleRLastScan?> readLastScan() async {
    try {
      final prefs = await _prefs;
      final raw = prefs.getString(keyLastScan);
      if (raw == null || raw.isEmpty) return null;
      final decoded = json.decode(raw);
      if (decoded is! Map) return null;
      return RuleRLastScan.fromJson(Map<String, dynamic>.from(decoded));
    } catch (e) {
      debugPrint('[RuleR] 读取上次扫描摘要失败: $e');
      return null;
    }
  }

  Future<void> writeLastScan(RuleRLastScan scan) async {
    try {
      final prefs = await _prefs;
      await prefs.setString(keyLastScan, json.encode(scan.toJson()));
    } catch (e) {
      debugPrint('[RuleR] 写上次扫描摘要失败: $e');
    }
  }

  // ── UI 是否在前台（闹钟驱动扫描结束后据此决定是否退出服务）────

  Future<void> setUiForeground(bool value) async {
    try {
      final prefs = await _prefs;
      await prefs.setBool(keyUiForeground, value);
    } catch (e) {
      debugPrint('[RuleR] 写 UI 前台状态失败: $e');
    }
  }

  Future<bool> isUiForeground() async {
    try {
      final prefs = await _prefs;
      return prefs.getBool(keyUiForeground) ?? false;
    } catch (e) {
      return false;
    }
  }

  // ── 4h 边界快照（粗筛基准）────────────────────────────

  Future<RuleRSnapshot?> readSnapshot() async {
    try {
      final prefs = await _prefs;
      final raw = prefs.getString(keySnapshot);
      if (raw == null || raw.isEmpty) return null;
      final decoded = json.decode(raw);
      if (decoded is! Map) return null;
      return RuleRSnapshot.fromJson(Map<String, dynamic>.from(decoded));
    } catch (e) {
      debugPrint('[RuleR] 读取快照失败: $e');
      return null;
    }
  }

  Future<void> writeSnapshot(RuleRSnapshot snapshot) async {
    try {
      final prefs = await _prefs;
      await prefs.setString(keySnapshot, json.encode(snapshot.toJson()));
    } catch (e) {
      debugPrint('[RuleR] 写入快照失败: $e');
    }
  }

  // ── exchangeInfo 缓存（tickSize / pricePrecision）───────

  Future<RuleRExchangeInfo?> readExchangeInfo() async {
    try {
      final prefs = await _prefs;
      final raw = prefs.getString(keyExchangeInfo);
      if (raw == null || raw.isEmpty) return null;
      final decoded = json.decode(raw);
      if (decoded is! Map) return null;
      return RuleRExchangeInfo.fromJson(Map<String, dynamic>.from(decoded));
    } catch (e) {
      debugPrint('[RuleR] 读取 exchangeInfo 缓存失败: $e');
      return null;
    }
  }

  /// 读取仍在有效期内的 exchangeInfo 缓存；过期返回 null。
  Future<RuleRExchangeInfo?> readFreshExchangeInfo(
    DateTime nowUtc, {
    Duration ttl = exchangeInfoTtl,
  }) async {
    final cached = await readExchangeInfo();
    if (cached == null) return null;
    if (nowUtc.difference(cached.savedAtUtc) > ttl) return null;
    return cached;
  }

  Future<void> writeExchangeInfo(RuleRExchangeInfo info) async {
    try {
      final prefs = await _prefs;
      await prefs.setString(keyExchangeInfo, json.encode(info.toJson()));
    } catch (e) {
      debugPrint('[RuleR] 写入 exchangeInfo 缓存失败: $e');
    }
  }
}

/// 4h 边界时的全市场 lastPrice 快照。
///
/// [barOpenTimeUtc] 是「取快照这一刻刚刚收盘的 4h 根」的开盘时间，
/// 因此它的价格可近似该根的收盘价，供**下一根**扫描做粗筛基准：
/// `move_est = lastPrice_now / snapshot[barOpenTimeUtc - 4h] - 1`。
///
/// 粗筛阈值取 6%（而不是 8%）：快照取在收盘后约 90 秒，存在价格漂移，
/// 留 2pp 余量保证「触发的事件不会被粗筛漏掉」。
class RuleRSnapshot {
  final DateTime barOpenTimeUtc;
  final Map<String, double> prices;

  /// 采集时刻（UTC）。没有它就无法判断这份快照是不是「边界快照」——
  /// 真机 2026-12-13 的假阴性正是不看采集时刻、把补扫时落下的 bar 中间价
  /// 当成了上一根收盘价。老数据没有这个字段，读出来是 null（按非边界处理）。
  final DateTime? capturedAtUtc;

  const RuleRSnapshot({
    required this.barOpenTimeUtc,
    required this.prices,
    this.capturedAtUtc,
  });

  /// 采集时刻距 [prevBarCloseUtc] 的秒数（null = 没有采集时刻信息）。
  int? ageSecondsSince(DateTime prevBarCloseUtc) {
    final at = capturedAtUtc;
    if (at == null) return null;
    return at.toUtc().difference(prevBarCloseUtc.toUtc()).inSeconds;
  }

  Map<String, dynamic> toJson() => {
        'barOpenTimeUtc': barOpenTimeUtc.toUtc().toIso8601String(),
        'prices': prices,
        if (capturedAtUtc != null)
          'capturedAtUtc': capturedAtUtc!.toUtc().toIso8601String(),
      };

  factory RuleRSnapshot.fromJson(Map<String, dynamic> json) {
    final rawPrices = json['prices'];
    final prices = <String, double>{};
    if (rawPrices is Map) {
      rawPrices.forEach((k, v) {
        final d = (v as num?)?.toDouble();
        if (k is String && d != null) prices[k] = d;
      });
    }
    final rawCaptured = json['capturedAtUtc'];
    return RuleRSnapshot(
      barOpenTimeUtc:
          DateTime.parse(json['barOpenTimeUtc'] as String).toUtc(),
      prices: prices,
      capturedAtUtc: rawCaptured is String
          ? DateTime.parse(rawCaptured).toUtc()
          : null,
    );
  }
}

/// exchangeInfo 的本地缓存（只留格式化需要的两个字段）。
class RuleRExchangeInfo {
  final DateTime savedAtUtc;

  /// 合约 → 格式化信息。
  final Map<String, RuleRSymbolFilter> filters;

  const RuleRExchangeInfo({
    required this.savedAtUtc,
    required this.filters,
  });

  Map<String, dynamic> toJson() => {
        'savedAtUtc': savedAtUtc.toUtc().toIso8601String(),
        'filters': filters.map((k, v) => MapEntry(k, v.toJson())),
      };

  factory RuleRExchangeInfo.fromJson(Map<String, dynamic> json) {
    final filters = <String, RuleRSymbolFilter>{};
    final raw = json['filters'];
    if (raw is Map) {
      raw.forEach((k, v) {
        if (k is String && v is Map) {
          filters[k] =
              RuleRSymbolFilter.fromJson(Map<String, dynamic>.from(v));
        }
      });
    }
    return RuleRExchangeInfo(
      savedAtUtc: DateTime.parse(json['savedAtUtc'] as String).toUtc(),
      filters: filters,
    );
  }
}
