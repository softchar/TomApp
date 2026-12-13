import 'package:flutter/material.dart';
import 'package:tomapp/models/rule_r_observation.dart';
import 'package:tomapp/services/rule_r/rule_r_message.dart';
import 'package:tomapp/services/rule_r/rule_r_store.dart';
import 'package:tomapp/services/theme_provider.dart';
import 'package:tomapp/widgets/ai_interpretation_sheet.dart';

/// 规则 R 观察记录列表。
///
/// 这些记录以往只存在于本地通知里（划掉就没了），本页把它们显示出来，
/// 并给每条记录一个「AI 解读」入口——用的还是同一套 prompt 契约与三道闸门。
///
/// 口径：规则 R 只做**观察提醒**，不是买入信号；本文案不得删改这句。
class RuleRObservationsScreen extends StatefulWidget {
  final RuleRStore? store;

  const RuleRObservationsScreen({super.key, this.store});

  @override
  State<RuleRObservationsScreen> createState() =>
      _RuleRObservationsScreenState();
}

class _RuleRObservationsScreenState extends State<RuleRObservationsScreen> {
  /// 列表最多展示的条数（存储上限 1000，太久远的记录没有观察价值）。
  static const int _maxDisplay = 50;

  late final RuleRStore _store;
  late Future<List<RuleRObservation>> _future;

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? RuleRStore();
    _future = _load();
  }

  Future<List<RuleRObservation>> _load() async {
    final records = await _store.readPaperRecords();
    // 存储是追加写，最新的在末尾；展示要新的在上。
    final newestFirst = records.reversed.toList(growable: false);
    if (newestFirst.length > _maxDisplay) {
      return newestFirst.sublist(0, _maxDisplay);
    }
    return newestFirst;
  }

  Future<void> _reload() async {
    setState(() => _future = _load());
    await _future;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: const Text('规则 R 观察记录'),
        backgroundColor: AppColors.surface,
        actions: [
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: _reload,
          ),
        ],
      ),
      body: Column(
        children: [
          _banner(),
          Expanded(
            child: FutureBuilder<List<RuleRObservation>>(
              future: _future,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  );
                }
                final records = snapshot.data ?? const <RuleRObservation>[];
                if (records.isEmpty) {
                  return const Center(
                    child: Padding(
                      padding: EdgeInsets.all(AppSpacing.md),
                      child: Text('暂无观察记录', style: AppTextStyles.bodyMedium),
                    ),
                  );
                }
                return ListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
                  itemCount: records.length,
                  itemBuilder: (context, i) => _ObservationRow(
                    observation: records[i],
                  ),
                );
              },
            ),
          ),
          _footer(),
        ],
      ),
    );
  }

  Widget _banner() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
          vertical: AppSpacing.xs + 2, horizontal: AppSpacing.md),
      color: AppColors.surfaceVariant,
      child: const Text(
        '4h 收盘后评估 · 命中才记录 · 保留最近 $_maxDisplay 条',
        style: AppTextStyles.bodySmall,
        textAlign: TextAlign.center,
      ),
    );
  }

  Widget _footer() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
          vertical: AppSpacing.sm, horizontal: AppSpacing.md),
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(top: BorderSide(color: AppColors.border, width: 1)),
      ),
      child: const Text(
        '观察提醒，不是买入信号；同类事件扣费后中位 +0.4%、胜率 51%，没有验证过的优势。',
        style: AppTextStyles.bodySmall,
        textAlign: TextAlign.center,
      ),
    );
  }
}

class _ObservationRow extends StatelessWidget {
  final RuleRObservation observation;

  const _ObservationRow({required this.observation});

  @override
  Widget build(BuildContext context) {
    final o = observation;
    return Card(
      color: AppColors.surface,
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: AppColors.border, width: 0.5),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => showAiObservationSheet(context, o),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm + 2, vertical: AppSpacing.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      o.symbol,
                      style: AppTextStyles.bodyMedium
                          .copyWith(fontWeight: FontWeight.bold),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    RuleRMessage.formatEventTimeUtc8(o.barCloseTimeUtc),
                    style: AppTextStyles.labelSmall,
                  ),
                  const SizedBox(width: 6),
                  const Icon(Icons.auto_awesome,
                      size: 14, color: AppColors.info),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                '4h ${RuleRMessage.formatPct(o.movePct)}'
                ' ｜ 量比 ${o.volRatio.toStringAsFixed(2)}'
                ' ｜ 前 20 根 ${RuleRMessage.formatPct(o.prior20Pct)}'
                ' ｜ 日额 ${RuleRMessage.formatYi(o.liqUsdt)} 亿',
                style: AppTextStyles.labelSmall,
              ),
              const SizedBox(height: 2),
              Text(
                '入场 ${RuleRMessage.formatPrice(o.entry, tickSize: o.tickSize)}'
                ' ｜ 止损 ${RuleRMessage.formatPrice(o.stop, tickSize: o.tickSize)}'
                ' ｜ 目标 ${RuleRMessage.formatPrice(o.target, tickSize: o.tickSize)}',
                style: AppTextStyles.labelSmall,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
