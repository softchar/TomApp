import 'package:flutter/material.dart';
import 'package:tomapp/services/theme_provider.dart';

/// 顶部合约快捷标签条（纯展示，无 provider 依赖）。
///
/// 存在理由：高亮状态必须是**输入**，不能靠 widget 自己记。
/// 旧实现把高亮建立在「只有 MarketOverviewProvider 变化才重建」的 Consumer 上，
/// 而 `KlineProvider.symbol` 是用 `context.read` 取的一次性值——切换合约后
/// provider 已通知，这个 widget 却没重建，高亮就停在旧合约上。
///
/// 现在由调用方把 `selectedSymbol` 传进来，谁负责监听就由调用方决定。
class KlineSymbolChips extends StatelessWidget {
  /// 完整合约名（含 USDT），展示时自动去掉后缀。
  final List<String> symbols;

  /// 当前选中合约的全名；null 表示无选中（全部不高亮）。
  final String? selectedSymbol;

  final ValueChanged<String> onSelect;

  const KlineSymbolChips({
    super.key,
    required this.symbols,
    required this.selectedSymbol,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    if (symbols.isEmpty) return const SizedBox.shrink();
    return Container(
      color: AppColors.background,
      // 56 = 40（标签可点高度）+ 上下各 8 的内边距
      height: 56,
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
        itemCount: symbols.length,
        separatorBuilder: (context, index) =>
            const SizedBox(width: AppSpacing.sm),
        itemBuilder: (context, index) {
          final full = symbols[index];
          return KlineSymbolChip(
            key: ValueKey('kline-chip-$full'),
            symbol: full,
            isSelected: full == selectedSymbol,
            onTap: () => onSelect(full),
          );
        },
      ),
    );
  }
}

/// 单个合约标签。
class KlineSymbolChip extends StatelessWidget {
  /// 完整合约名（含 USDT）。
  final String symbol;

  /// 是否选中。**只由入参决定**，widget 不持有选择状态。
  final bool isSelected;

  final VoidCallback onTap;

  const KlineSymbolChip({
    super.key,
    required this.symbol,
    required this.isSelected,
    required this.onTap,
  });

  /// 展示名：去掉 USDT 后缀。
  String get displayName => symbol.replaceAll('USDT', '');

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      // 视觉高度不变，可点高度撑到 40（Android 建议 ≥44，标签行高 50 所限取 40）
      child: Container(
        height: 40,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        decoration: BoxDecoration(
          color: isSelected ? AppColors.primary : AppColors.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isSelected ? AppColors.primary : AppColors.border,
          ),
        ),
        child: Text(
          displayName,
          style: AppTextStyles.labelMedium.copyWith(
            fontWeight: FontWeight.bold,
            color: isSelected ? AppColors.onBackground : AppColors.textSecondary,
          ),
        ),
      ),
    );
  }
}
