import 'ai_budget_store.dart';
import 'ai_cache_store.dart';
import 'ai_client.dart';
import 'ai_config.dart';
import 'ai_fallback_formatter.dart';
import 'ai_grounding_check.dart';
import 'ai_interpretation.dart';
import 'ai_prompt_builder.dart';
import 'ai_signal_context.dart';

/// 一次解读的最终结果分类。UI 只认这些分支，不认异常。
enum AiOutcomeKind {
  /// 云端成功（含首次调用与重试成功）。
  success,

  /// 命中本地缓存（未产生调用、未计费）。
  fromCache,

  /// 总开关关闭。
  disabled,

  /// 开关开了但 key/模型缺失。
  notConfigured,

  /// 当日次数超限。
  overBudget,

  /// 网络/HTTP/鉴权失败。
  aiError,

  /// 两次都拿不到合法结构。
  parseError,

  /// 两次都出现输入中不存在的数字。
  ungrounded,

  /// 行情数据不可用（拿不到已收盘 K 线）：不调用模型，直接本地摘要。
  noMarketData,
}

class AiAnalysisOutcome {
  final AiOutcomeKind kind;
  final AiAnalysisRecord? record;

  /// 降级文案：**任何** kind 都非空，保证 UI 永远有内容可显示。
  final String fallbackText;

  /// 给用户看的一句话原因。
  final String message;

  /// 被判定为"输入中不存在"的数字（仅 ungrounded 时有值）。
  final List<String> ungroundedNumbers;

  const AiAnalysisOutcome({
    required this.kind,
    required this.fallbackText,
    this.record,
    this.message = '',
    this.ungroundedNumbers = const [],
  });

  bool get isAiResult =>
      kind == AiOutcomeKind.success || kind == AiOutcomeKind.fromCache;

  bool get isDegraded => !isAiResult;
}

/// 解读编排服务。
///
/// 顺序：配置检查 → 缓存 → 预算 → 调用 → 结构校验 → 数值对齐 → 落缓存。
/// 任何一步失败都返回**带降级文案**的结果，绝不抛异常给 UI。
class AiAnalysisService {
  /// 结构/对齐失败时最多尝试次数（1 次重试）。网络错误直接降级，不重试——
  /// 断网时重试只会让用户多等 45 秒。
  static const int maxAttempts = 2;

  final AiClient client;
  final AiConfig Function() configProvider;
  final AiBudgetStore budget;
  final AiCacheStore cache;
  final DateTime Function() clock;

  AiAnalysisService({
    required this.client,
    required this.configProvider,
    AiBudgetStore? budgetStore,
    AiCacheStore? cacheStore,
    DateTime Function()? clock,
  })  : budget = budgetStore ?? AiBudgetStore(clock: clock),
        cache = cacheStore ?? AiCacheStore(),
        clock = clock ?? DateTime.now;

  String _cacheKeyFor(AiSignalContext ctx) =>
      'v${AiPromptBuilder.version}|${ctx.cacheKey}';

  Future<AiAnalysisOutcome> analyze(
    AiSignalContext ctx, {
    bool forceRefresh = false,
  }) async {
    final fallback = AiFallbackFormatter.format(ctx);
    final config = configProvider();

    if (!config.enabled) {
      return AiAnalysisOutcome(
        kind: AiOutcomeKind.disabled,
        fallbackText: fallback,
        message: 'AI 解读未开启',
      );
    }
    if (!config.isConfigured) {
      return AiAnalysisOutcome(
        kind: AiOutcomeKind.notConfigured,
        fallbackText: fallback,
        message: '未填写 API Key，已显示本地摘要',
      );
    }

    final cacheKey = _cacheKeyFor(ctx);
    if (!forceRefresh) {
      final cached = await cache.read(cacheKey);
      if (cached != null) {
        return AiAnalysisOutcome(
          kind: AiOutcomeKind.fromCache,
          record: cached,
          fallbackText: fallback,
        );
      }
    }

    // 调用前先看额度：超限不花钱、不等待。
    final status = await budget.status(config.dailyLimit);
    if (status.exceeded) {
      return AiAnalysisOutcome(
        kind: AiOutcomeKind.overBudget,
        fallbackText: fallback,
        message: '已达到今日 ${config.dailyLimit} 次上限，已显示本地摘要',
      );
    }

    // 没有已收盘 K 线 = 上下文不完整：调用只会产出低质答案，直接降级。
    if (ctx.bars.isEmpty) {
      return AiAnalysisOutcome(
        kind: AiOutcomeKind.noMarketData,
        fallbackText: fallback,
        message: '行情数据不可用，已显示本地摘要',
      );
    }

    final prompt = AiPromptBuilder.build(ctx);
    final allowed = AiGroundingCheck.allowedNumbers(ctx);

    AiParseFailure? lastParseFailure;
    List<String> lastUngrounded = const [];

    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        final completion = await client.complete(
          config: config,
          request: AiRequest(system: prompt.system, user: prompt.user),
        );

        final budgetAfter = await budget.consume(
          dailyLimit: config.dailyLimit,
          promptTokens: completion.promptTokens,
          completionTokens: completion.completionTokens,
        );
        if (budgetAfter == null) {
          return AiAnalysisOutcome(
            kind: AiOutcomeKind.overBudget,
            fallbackText: fallback,
            message: '已达到今日 ${config.dailyLimit} 次上限，已显示本地摘要',
          );
        }

        final parsed = AiInterpretationParser.parse(completion.text);
        if (!parsed.isOk) {
          lastParseFailure = parsed.failure;
          continue;
        }

        final grounding = AiGroundingCheck.check(
          interpretation: parsed.value!,
          allowed: allowed,
        );
        if (!grounding.ok) {
          lastUngrounded = grounding.ungrounded;
          continue;
        }

        final record = AiAnalysisRecord(
          interpretation: parsed.value!,
          model: config.model,
          promptTokens: completion.promptTokens,
          completionTokens: completion.completionTokens,
          generatedAt: clock().toUtc(),
        );
        await cache.write(cacheKey, record);
        return AiAnalysisOutcome(
          kind: AiOutcomeKind.success,
          record: record,
          fallbackText: fallback,
        );
      } on AiException catch (e) {
        return AiAnalysisOutcome(
          kind: AiOutcomeKind.aiError,
          fallbackText: fallback,
          message: e.userMessage,
        );
      }
    }

    if (lastUngrounded.isNotEmpty) {
      return AiAnalysisOutcome(
        kind: AiOutcomeKind.ungrounded,
        fallbackText: fallback,
        message: 'AI 输出了输入中不存在的数字（${lastUngrounded.take(3).join("、")}），已改用本地摘要',
        ungroundedNumbers: lastUngrounded,
      );
    }
    return AiAnalysisOutcome(
      kind: AiOutcomeKind.parseError,
      fallbackText: fallback,
      message: lastParseFailure == null
          ? 'AI 输出结构异常，已改用本地摘要'
          : '${AiParseResult.fail(lastParseFailure, null).userMessage}，已改用本地摘要',
    );
  }

  /// 设置页「测试连接」：一次最小请求，验证 key/模型/网络。
  /// 抛出 [AiException] 由调用方转成提示文案。
  Future<AiCompletion> ping(AiConfig config) {
    return client.complete(
      config: config,
      request: const AiRequest(
        system: '你是连通性测试助手。',
        user: '只输出 JSON：{"ok":true}',
        maxTokens: 32,
      ),
    );
  }
}
