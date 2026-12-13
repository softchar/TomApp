import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:tomapp/models/rebound_signal.dart';
import 'package:tomapp/providers/ai_analysis_provider.dart';
import 'package:tomapp/services/ai/ai_analysis_service.dart';
import 'package:tomapp/services/ai/ai_config.dart';
import 'package:tomapp/services/ai/ai_interpretation.dart';
import 'package:tomapp/services/theme_provider.dart';

/// 打开「AI 解读」底部弹窗。
///
/// 调用方只给信号，不关心取数/预算/降级——全部由 [AiAnalysisProvider] 处理。
Future<void> showAiInterpretationSheet(
  BuildContext context,
  ReboundSignal signal, {
  bool forceRefresh = false,
}) {
  final provider = context.read<AiAnalysisProvider>();
  provider.analyze(signal, forceRefresh: forceRefresh);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => ChangeNotifierProvider<AiAnalysisProvider>.value(
      value: provider,
      child: _AiInterpretationBody(signal: signal),
    ),
  );
}

class _AiInterpretationBody extends StatelessWidget {
  final ReboundSignal signal;

  const _AiInterpretationBody({required this.signal});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AiAnalysisProvider>().stateFor(signal);
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.78,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _header(context, state),
              const Divider(height: 1, color: AppColors.border),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(
                      AppSpacing.md, AppSpacing.sm, AppSpacing.md, AppSpacing.sm),
                  child: _content(context, state),
                ),
              ),
              _footer(context, state),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context, AiViewState state) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          AppSpacing.md, AppSpacing.sm, AppSpacing.xs, AppSpacing.xs),
      child: Row(
        children: [
          const Icon(Icons.auto_awesome, size: 18, color: AppColors.info),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('AI 解读', style: AppTextStyles.bodyMedium),
                Text(
                  '${signal.symbol} · ${signal.timeframe} · ${_hhmm(signal.timestamp)}',
                  style: AppTextStyles.labelSmall,
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '重新解读',
            iconSize: 18,
            onPressed: state.phase == AiViewPhase.loading
                ? null
                : () => context
                    .read<AiAnalysisProvider>()
                    .analyze(signal, forceRefresh: true),
            icon: const Icon(Icons.refresh, color: AppColors.textSecondary),
          ),
          IconButton(
            tooltip: '关闭',
            iconSize: 18,
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close, color: AppColors.textSecondary),
          ),
        ],
      ),
    );
  }

  Widget _content(BuildContext context, AiViewState state) {
    switch (state.phase) {
      case AiViewPhase.idle:
      case AiViewPhase.loading:
        return const Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Center(
            child: Column(
              children: [
                SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(height: 12),
                Text('正在读取最近 K 线与资金费率…', style: AppTextStyles.labelSmall),
              ],
            ),
          ),
        );
      case AiViewPhase.ready:
        return _readyContent(state.outcome!.record!);
      case AiViewPhase.degraded:
        return _degradedContent(state);
    }
  }

  Widget _readyContent(AiAnalysisRecord record) {
    final interpretation = record.interpretation;
    final children = <Widget>[
      _sectionTitle('发生了什么'),
      Text(interpretation.summary, style: AppTextStyles.bodySmall),
      const SizedBox(height: AppSpacing.sm),
    ];

    if (interpretation.evidenceFor.isNotEmpty) {
      children.add(_sectionTitle('支持证据'));
      children.addAll(
          interpretation.evidenceFor.map((e) => _bullet(e, AppColors.success)));
      children.add(const SizedBox(height: AppSpacing.sm));
    }

    children.add(_sectionTitle('反向证据'));
    children.addAll(
        interpretation.evidenceAgainst.map((e) => _bullet(e, AppColors.warning)));
    children.add(const SizedBox(height: AppSpacing.sm));

    children.add(_sectionTitle('失效条件'));
    children.add(Text(interpretation.invalidation, style: AppTextStyles.bodySmall));

    if (interpretation.unknownNotes.isNotEmpty) {
      children.add(const SizedBox(height: AppSpacing.sm));
      children.add(_sectionTitle('输入中没有的信息'));
      children.addAll(interpretation.unknownNotes
          .map((e) => _bullet(e, AppColors.textTertiary)));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }

  Widget _degradedContent(AiViewState state) {
    final outcome = state.outcome;
    final String reason;
    if (state.loadError != null) {
      reason = state.loadError!;
    } else if (outcome != null && outcome.message.isNotEmpty) {
      reason = outcome.message;
    } else {
      reason = '已改用本地摘要';
    }
    final fallbackText = outcome?.fallbackText ?? '暂无可用摘要。';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm, vertical: AppSpacing.xs),
          decoration: BoxDecoration(
            color: AppColors.warning.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              const Icon(Icons.info_outline, size: 14, color: AppColors.warning),
              const SizedBox(width: 6),
              Expanded(
                child: Text(reason,
                    style: AppTextStyles.labelSmall
                        .copyWith(color: AppColors.warning)),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        _sectionTitle('本地规则摘要'),
        Text(fallbackText, style: AppTextStyles.bodySmall),
        if (outcome != null && outcome.kind == AiOutcomeKind.notConfigured) ...[
          const SizedBox(height: AppSpacing.sm),
          const Text('到「我 → AI 解读设置」填写 API Key 后可获得云端解读。',
              style: AppTextStyles.labelSmall),
        ],
      ],
    );
  }

  Widget _footer(BuildContext context, AiViewState state) {
    final record = state.outcome?.record;
    final usage = record == null
        ? ''
        : '${record.model} · ${record.promptTokens + record.completionTokens} tokens · ≈${AiCost.formatYuan(AiCost.estimateYuan(promptTokens: record.promptTokens, completionTokens: record.completionTokens))} 元';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(
          AppSpacing.md, AppSpacing.xs, AppSpacing.md, AppSpacing.sm),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AppColors.border, width: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (usage.isNotEmpty)
            Text(usage, style: AppTextStyles.labelSmall),
          const SizedBox(height: 2),
          const Text(
            'AI 只做解读与反证，不构成投资建议；历史回测需打 30-50% 折扣。',
            style: AppTextStyles.labelSmall,
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(
        text,
        style: AppTextStyles.labelMedium.copyWith(fontWeight: FontWeight.bold),
      ),
    );
  }

  Widget _bullet(String text, Color color) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 5, right: 5),
            child: Container(
              width: 4,
              height: 4,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
          ),
          Expanded(child: Text(text, style: AppTextStyles.bodySmall)),
        ],
      ),
    );
  }

  static String _hhmm(DateTime t) {
    final local = t.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}';
  }
}
