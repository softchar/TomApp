import 'package:flutter/foundation.dart';
import 'package:tomapp/models/rebound_signal.dart';
import 'package:tomapp/services/ai/ai_analysis_service.dart';
import 'package:tomapp/services/ai/ai_cache_store.dart';
import 'package:tomapp/services/ai/ai_client.dart';
import 'package:tomapp/services/ai/ai_context_loader.dart';
import 'package:tomapp/services/ai/ai_settings.dart';

/// 单条信号的解读状态机。
enum AiViewPhase {
  /// 还没请求过。
  idle,

  /// 正在取数据/调模型。
  loading,

  /// 拿到云端结构化解读。
  ready,

  /// 任何一种降级（未开启、无网、超预算、校验失败、取数失败）。
  degraded,
}

class AiViewState {
  final AiViewPhase phase;
  final AiAnalysisOutcome? outcome;

  /// 取上下文阶段的错误（K 线不足、网络失败）。
  final String? loadError;

  const AiViewState({
    required this.phase,
    this.outcome,
    this.loadError,
  });

  static const AiViewState idle = AiViewState(phase: AiViewPhase.idle);
}

/// AI 解读的 Provider（UI 只认它，不直接碰 service）。
///
/// 按信号缓存状态：同一个信号重复打开弹窗不会重复计费（service 里还有一层
/// 落盘缓存，Provider 这层只是避免重复 loading 抖动）。
class AiAnalysisProvider extends ChangeNotifier {
  final AiSettings settings;
  final AiContextLoader loader;
  final AiAnalysisService service;

  final Map<String, AiViewState> _states = {};

  AiAnalysisProvider({
    required this.settings,
    AiContextLoader? contextLoader,
    AiClient? client,
    AiCacheStore? cacheStore,
    AiAnalysisService? analysisService,
  })  : loader = contextLoader ?? ReboundAiContextLoader(),
        service = analysisService ??
            AiAnalysisService(
              client: client ?? OpenAiCompatClient(),
              configProvider: () => settings.config,
              cacheStore: cacheStore,
            );

  AiViewState stateFor(ReboundSignal signal) =>
      _states[_key(signal)] ?? AiViewState.idle;

  /// 信号维度的稳定 key（symbol + 周期 + 确认 K 线时间）。
  static String _key(ReboundSignal s) =>
      '${s.symbol}|${s.timeframe}|${s.timestamp.millisecondsSinceEpoch}';

  Future<void> analyze(ReboundSignal signal, {bool forceRefresh = false}) async {
    final key = _key(signal);
    final current = _states[key];
    if (current != null && current.phase == AiViewPhase.loading) return;

    _states[key] = const AiViewState(phase: AiViewPhase.loading);
    notifyListeners();

    try {
      final context = await loader.load(signal);
      final outcome =
          await service.analyze(context, forceRefresh: forceRefresh);
      _states[key] = AiViewState(
        phase: outcome.isAiResult ? AiViewPhase.ready : AiViewPhase.degraded,
        outcome: outcome,
      );
    } catch (e) {
      _states[key] = AiViewState(
        phase: AiViewPhase.degraded,
        loadError: _humanizeLoadError(e),
      );
    }
    notifyListeners();
  }

  void reset(ReboundSignal signal) {
    _states.remove(_key(signal));
    notifyListeners();
  }

  /// 设置变化后清空状态，避免用旧 key 展示旧结果。
  void clearAll() {
    _states.clear();
    notifyListeners();
  }

  static String _humanizeLoadError(Object e) {
    final text = e.toString();
    if (e is StateError) return e.message;
    if (text.contains('超时') || text.contains('Timeout')) {
      return '行情数据请求超时，稍后重试';
    }
    return '行情数据获取失败，稍后重试';
  }
}
