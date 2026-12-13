import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:tomapp/services/ai/ai_budget_store.dart';
import 'package:tomapp/services/ai/ai_client.dart';
import 'package:tomapp/services/ai/ai_config.dart';
import 'package:tomapp/services/ai/ai_settings.dart';
import 'package:tomapp/services/theme_provider.dart';

/// AI 解读设置页。
///
/// 只做三件事：填 key/模型、开关、看用量。所有校验都在保存时给出显式提示，
/// 不静默吞掉用户输入（key 为空的常见原因是粘贴时带了空格）。
class AiSettingsScreen extends StatefulWidget {
  const AiSettingsScreen({super.key});

  @override
  State<AiSettingsScreen> createState() => _AiSettingsScreenState();
}

class _AiSettingsScreenState extends State<AiSettingsScreen> {
  late final TextEditingController _baseUrlController;
  late final TextEditingController _modelController;
  late final TextEditingController _keyController;
  late final TextEditingController _limitController;

  bool _enabled = false;
  bool _obscureKey = true;
  bool _testing = false;
  String? _testResult;
  bool _testOk = false;

  final AiBudgetStore _budget = AiBudgetStore();
  AiBudgetStatus? _status;

  @override
  void initState() {
    super.initState();
    final config = context.read<AiSettings>().config;
    _baseUrlController = TextEditingController(text: config.baseUrl);
    _modelController = TextEditingController(text: config.model);
    _keyController = TextEditingController(text: config.apiKey);
    _limitController =
        TextEditingController(text: config.dailyLimit.toString());
    _enabled = config.enabled;
    _loadStatus();
  }

  @override
  void dispose() {
    _baseUrlController.dispose();
    _modelController.dispose();
    _keyController.dispose();
    _limitController.dispose();
    super.dispose();
  }

  Future<void> _loadStatus() async {
    final status = await _budget.status(_currentConfig().dailyLimit);
    if (mounted) setState(() => _status = status);
  }

  AiConfig _currentConfig() {
    return AiConfig(
      enabled: _enabled,
      baseUrl: _baseUrlController.text,
      model: _modelController.text,
      apiKey: _keyController.text,
      dailyLimit: int.tryParse(_limitController.text.trim()) ??
          AiConfig.defaultDailyLimit,
    );
  }

  Future<void> _save() async {
    final limit = int.tryParse(_limitController.text.trim());
    if (limit == null || limit <= 0) {
      _toast('每日上限必须是正整数');
      return;
    }
    final key = _keyController.text.trim();
    if (_enabled && key.isEmpty) {
      _toast('开启前请先填写 API Key');
      return;
    }
    await context.read<AiSettings>().save(_currentConfig());
    await _loadStatus();
    if (!mounted) return;
    _toast('已保存');
  }

  Future<void> _test() async {
    final config = _currentConfig().copyWith(enabled: true);
    if (config.apiKey.trim().isEmpty) {
      _toast('请先填写 API Key');
      return;
    }
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final completion = await OpenAiCompatClient().complete(
        config: config,
        request: const AiRequest(
          system: '你是连通性测试助手。',
          user: '只输出 JSON：{"ok":true}',
          maxTokens: 32,
        ),
      );
      setState(() {
        _testOk = true;
        _testResult = '连接成功 · ${completion.latency.inMilliseconds}ms · '
            '${completion.promptTokens + completion.completionTokens} tokens';
      });
    } on AiException catch (e) {
      setState(() {
        _testOk = false;
        _testResult = '失败：${e.userMessage}'
            '${e.statusCode != null ? " (HTTP ${e.statusCode})" : ""}';
      });
    } catch (e) {
      setState(() {
        _testOk = false;
        _testResult = '失败：$e';
      });
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  void _toast(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: const Text('AI 解读设置'),
        backgroundColor: AppColors.surface,
      ),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.md),
        children: [
          _card(
            children: [
              SwitchListTile(
                value: _enabled,
                onChanged: (v) => setState(() => _enabled = v),
                title: const Text('启用 AI 解读', style: AppTextStyles.bodyMedium),
                subtitle: const Text(
                  '关闭时信号详情只显示本地规则摘要',
                  style: AppTextStyles.labelSmall,
                ),
                contentPadding: EdgeInsets.zero,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          _card(
            children: [
              _field(
                label: 'API Base URL',
                controller: _baseUrlController,
                hint: AiConfig.defaultBaseUrl,
                helper: 'OpenAI 兼容端点。DeepSeek 国内直连，不需要代理。',
              ),
              const SizedBox(height: AppSpacing.sm),
              _field(
                label: '模型名',
                controller: _modelController,
                hint: AiConfig.defaultModel,
                helper: '如 deepseek-flash（便宜）/ deepseek-v4-pro（更强更贵）。',
              ),
              const SizedBox(height: AppSpacing.sm),
              _field(
                label: 'API Key',
                controller: _keyController,
                hint: 'sk-...',
                obscure: _obscureKey,
                helper: '自备 key。以应用私有目录明文保存，不上传、不导出。',
                suffix: IconButton(
                  iconSize: 18,
                  icon: Icon(
                    _obscureKey ? Icons.visibility_off : Icons.visibility,
                    color: AppColors.textSecondary,
                  ),
                  onPressed: () => setState(() => _obscureKey = !_obscureKey),
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              _field(
                label: '每日调用上限',
                controller: _limitController,
                hint: AiConfig.defaultDailyLimit.toString(),
                keyboardType: TextInputType.number,
                helper: '超过上限自动降级为本地摘要，防止误触/脚本烧额度。',
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _testing ? null : _test,
                  child: _testing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('测试连接'),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: ElevatedButton(
                  onPressed: _save,
                  child: const Text('保存'),
                ),
              ),
            ],
          ),
          if (_testResult != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Row(
              children: [
                Icon(
                  _testOk ? Icons.check_circle : Icons.error_outline,
                  size: 14,
                  color: _testOk ? AppColors.success : AppColors.destructive,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _testResult!,
                    style: AppTextStyles.labelSmall.copyWith(
                      color: _testOk ? AppColors.success : AppColors.destructive,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          _card(
            children: [
              const Text('本月用量', style: AppTextStyles.labelMedium),
              const SizedBox(height: AppSpacing.xs),
              Text(
                status == null
                    ? '读取中…'
                    : '今日 ${status.usedToday}/${status.dailyLimit} 次 · '
                        '本月 ${status.totalTokensMonth} tokens · '
                        '≈${AiCost.formatYuan(status.estimatedYuanMonth)} 元',
                style: AppTextStyles.bodySmall,
              ),
              const SizedBox(height: AppSpacing.xs),
              const Text(
                '费用按高峰价上界估算；空闲时段（含周末）实际约为一半。'
                '一次解读约 0.002–0.004 元。',
                style: AppTextStyles.labelSmall,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          const Text(
            '口径说明\n'
            '· AI 只做「把已算好的信号翻译成人话 + 列反向证据 + 给失效条件」，'
            '不预测方向、不给目标价、不给仓位。\n'
            '· 每条输出都会校验：数字必须能在输入里找到，否则整条作废并降级。\n'
            '· 同一根 K 线的解读会缓存，重复打开不重复计费。\n'
            '· 不构成投资建议，历史回测需打 30-50% 折扣。',
            style: AppTextStyles.labelSmall,
          ),
          const SizedBox(height: AppSpacing.md),
        ],
      ),
    );
  }

  Widget _card({required List<Widget> children}) {
    return Container(
      padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md, vertical: AppSpacing.sm),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  Widget _field({
    required String label,
    required TextEditingController controller,
    String? hint,
    String? helper,
    bool obscure = false,
    TextInputType? keyboardType,
    Widget? suffix,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: AppTextStyles.labelSmall),
        const SizedBox(height: 4),
        TextField(
          controller: controller,
          obscureText: obscure,
          keyboardType: keyboardType,
          style: AppTextStyles.bodySmall,
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: AppTextStyles.labelSmall,
            isDense: true,
            suffixIcon: suffix,
            border: const OutlineInputBorder(),
          ),
        ),
        if (helper != null) ...[
          const SizedBox(height: 3),
          Text(helper, style: AppTextStyles.labelSmall),
        ],
      ],
    );
  }
}
