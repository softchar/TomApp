/// AI 分析配置（不可变值对象）。
///
/// 只描述"用什么模型、连哪里、预算多少"，不持有任何网络/存储依赖，
/// 便于在纯函数里直接构造（per AI 集成方案 §4.2）。
class AiConfig {
  /// DeepSeek 官方 OpenAI 兼容端点。国内直连，不需要代理。
  static const String defaultBaseUrl = 'https://api.deepseek.com';
  static const String defaultModel = 'deepseek-flash';
  static const int defaultDailyLimit = 50;

  /// 总开关。关闭时不发起任何网络请求，UI 直接走本地模板摘要。
  final bool enabled;

  /// OpenAI 兼容 base URL（不带结尾斜杠，不带 /chat/completions）。
  final String baseUrl;

  /// 模型名，如 `deepseek-flash`。
  final String model;

  /// 用户自备 API Key。绝不内置厂商 key——客户端 key 一定可被提取。
  final String apiKey;

  /// 每日调用上限（硬闸门，超限降级为本地摘要）。
  final int dailyLimit;

  const AiConfig({
    this.enabled = false,
    this.baseUrl = defaultBaseUrl,
    this.model = defaultModel,
    this.apiKey = '',
    this.dailyLimit = defaultDailyLimit,
  });

  /// 未配置任何东西的默认值。
  static const AiConfig initial = AiConfig();

  /// 归一化后的 base URL（去掉尾部斜杠）。
  String get normalizedBaseUrl {
    final trimmed = baseUrl.trim();
    if (trimmed.isEmpty) return defaultBaseUrl;
    return trimmed.replaceAll(RegExp(r'/+$'), '');
  }

  /// 是否可以真正发起调用。任何一项缺失都算未就绪。
  bool get isConfigured =>
      enabled &&
      apiKey.trim().isNotEmpty &&
      normalizedBaseUrl.isNotEmpty &&
      model.trim().isNotEmpty;

  AiConfig copyWith({
    bool? enabled,
    String? baseUrl,
    String? model,
    String? apiKey,
    int? dailyLimit,
  }) {
    return AiConfig(
      enabled: enabled ?? this.enabled,
      baseUrl: baseUrl ?? this.baseUrl,
      model: model ?? this.model,
      apiKey: apiKey ?? this.apiKey,
      dailyLimit: dailyLimit ?? this.dailyLimit,
    );
  }
}

/// 费用粗估（元）。按高峰价（2 元 / 8 元 每百万 token）计算，是上界的估计；
/// 空闲时段实际为一半。用于设置页展示"你大概花了多少"，不做账务。
class AiCost {
  static const double _peakInputYuanPerMillion = 2.0;
  static const double _peakOutputYuanPerMillion = 8.0;

  static double estimateYuan({
    required int promptTokens,
    required int completionTokens,
  }) {
    final input = promptTokens / 1000000 * _peakInputYuanPerMillion;
    final output = completionTokens / 1000000 * _peakOutputYuanPerMillion;
    return input + output;
  }

  /// 展示用：小于 0.01 元时保留 4 位小数，否则 2 位。
  static String formatYuan(double yuan) {
    if (yuan < 0.01) return yuan.toStringAsFixed(4);
    return yuan.toStringAsFixed(2);
  }
}
