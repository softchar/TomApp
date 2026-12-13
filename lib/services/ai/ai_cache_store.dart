import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_interpretation.dart';

/// AI 解读结果的本地缓存。
///
/// 作用不止"省 token"：LLM 在同一输入下输出并不稳定（T=0 也不保证），
/// 缓存让"同一根 K 线的解读"在用户眼里是一致的、可复述的——这是可复现性的
/// 工程替代方案（方案 §2.3 第 1 条）。
class AiCacheStore {
  static const String _key = 'ai_cache_v1';
  static const int maxEntries = 40;

  Future<AiAnalysisRecord?> read(String cacheKey) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final entry = decoded[cacheKey];
      if (entry is! Map) return null;
      return AiAnalysisRecord.fromJson(entry.cast<String, dynamic>());
    } catch (e) {
      debugPrint('AiCacheStore.read failed: $e');
      return null;
    }
  }

  Future<void> write(String cacheKey, AiAnalysisRecord record) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final map = <String, dynamic>{};
      final raw = prefs.getString(_key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            map[k.toString()] = v;
          });
        }
      }
      map[cacheKey] = record.toJson();
      await prefs.setString(_key, jsonEncode(_prune(map)));
    } catch (e) {
      debugPrint('AiCacheStore.write failed: $e');
    }
  }

  Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
    } catch (e) {
      debugPrint('AiCacheStore.clear failed: $e');
    }
  }

  /// 按生成时间保留最新 [maxEntries] 条，防止 prefs 无界增长。
  static Map<String, dynamic> _prune(Map<String, dynamic> map) {
    if (map.length <= maxEntries) return map;
    final entries = map.entries.toList()
      ..sort((a, b) => _generatedAt(b.value).compareTo(_generatedAt(a.value)));
    return Map.fromEntries(entries.take(maxEntries));
  }

  static DateTime _generatedAt(Object? value) {
    if (value is Map) {
      return DateTime.tryParse((value['generated_at'] ?? '').toString()) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    }
    return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }
}
