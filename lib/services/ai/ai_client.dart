import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'ai_config.dart';

/// 一次 LLM 请求。
class AiRequest {
  final String system;
  final String user;

  /// 是否要求模型输出 JSON 对象（OpenAI 兼容的 response_format）。
  final bool jsonMode;

  /// 低温度降低输出离散度。注意：DeepSeek 等推理模型在 T=0 下仍有随机性，
  /// 所以"可复现"靠的是缓存（同一根 K 线只算一次），不是靠温度。
  final double temperature;

  final int maxTokens;

  const AiRequest({
    required this.system,
    required this.user,
    this.jsonMode = true,
    this.temperature = 0.2,
    this.maxTokens = 700,
  });
}

/// 一次 LLM 响应（含用量，用于预算与费用展示）。
class AiCompletion {
  final String text;
  final int promptTokens;
  final int completionTokens;
  final Duration latency;

  const AiCompletion({
    required this.text,
    required this.promptTokens,
    required this.completionTokens,
    required this.latency,
  });
}

/// 失败分类。分类而非单一 `Exception`，是为了让上层能区分"该降级"
/// 和"该提示用户去改设置"。
enum AiErrorKind {
  /// 无网络 / DNS / 连接被重置。
  network,

  /// 请求超时。
  timeout,

  /// 4xx/5xx（含 429）。
  http,

  /// 401/403：key 无效或权限不足。
  auth,

  /// 429：限速。
  rateLimited,

  /// 响应体不是预期的 OpenAI 兼容结构。
  malformed,
}

class AiException implements Exception {
  final AiErrorKind kind;
  final String message;
  final int? statusCode;

  const AiException(this.kind, this.message, {this.statusCode});

  /// 给用户看的中文提示。
  String get userMessage {
    switch (kind) {
      case AiErrorKind.network:
        return '网络不可达，已改用本地摘要';
      case AiErrorKind.timeout:
        return 'AI 请求超时，已改用本地摘要';
      case AiErrorKind.auth:
        return 'API Key 无效或无权限，请到设置页检查';
      case AiErrorKind.rateLimited:
        return 'AI 接口限速，稍后再试';
      case AiErrorKind.http:
        return 'AI 接口返回 HTTP ${statusCode ?? "错误"}';
      case AiErrorKind.malformed:
        return 'AI 响应格式异常，已改用本地摘要';
    }
  }

  @override
  String toString() => 'AiException(${kind.name}, $message)';
}

/// LLM 客户端抽象。测试用 fake 实现，生产用 [OpenAiCompatClient]。
abstract class AiClient {
  Future<AiCompletion> complete({
    required AiConfig config,
    required AiRequest request,
  });
}

/// OpenAI 兼容的 `/chat/completions` 客户端（DeepSeek / Kimi / 智谱 等均可）。
class OpenAiCompatClient implements AiClient {
  final http.Client? _http;
  final Duration timeout;

  OpenAiCompatClient({http.Client? httpClient, this.timeout = const Duration(seconds: 45)})
      : _http = httpClient;

  @override
  Future<AiCompletion> complete({
    required AiConfig config,
    required AiRequest request,
  }) async {
    if (config.apiKey.trim().isEmpty) {
      throw const AiException(AiErrorKind.auth, 'api key is empty');
    }
    final uri = Uri.parse('${config.normalizedBaseUrl}/chat/completions');
    // DeepSeek 的思考模式默认打开：解读任务不需要思维链，关闭后延迟与输出 token 显著下降。
    // 该参数只对 DeepSeek 有效（其它 OpenAI 兼容服务可能因未知字段 400），故按域名限定。
    final isDeepSeek = config.normalizedBaseUrl.contains('deepseek');
    final body = jsonEncode({
      'model': config.model.trim(),
      'messages': [
        {'role': 'system', 'content': request.system},
        {'role': 'user', 'content': request.user},
      ],
      if (!isDeepSeek) 'temperature': request.temperature,
      'max_tokens': request.maxTokens,
      if (request.jsonMode) 'response_format': {'type': 'json_object'},
      if (isDeepSeek) 'thinking': {'type': 'disabled'},
    });

    final stopwatch = Stopwatch()..start();
    final client = _http ?? http.Client();
    try {
      final response = await client
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ${config.apiKey.trim()}',
            },
            body: body,
          )
          .timeout(timeout);
      stopwatch.stop();

      if (response.statusCode == 401 || response.statusCode == 403) {
        throw AiException(AiErrorKind.auth, 'HTTP ${response.statusCode}',
            statusCode: response.statusCode);
      }
      if (response.statusCode == 429) {
        throw const AiException(AiErrorKind.rateLimited, 'HTTP 429',
            statusCode: 429);
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw AiException(AiErrorKind.http, 'HTTP ${response.statusCode}',
            statusCode: response.statusCode);
      }

      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      return _parseCompletion(decoded, stopwatch.elapsed);
    } on AiException {
      rethrow;
    } on TimeoutException {
      throw const AiException(AiErrorKind.timeout, 'request timed out');
    } on SocketException catch (e) {
      throw AiException(AiErrorKind.network, e.message);
    } on http.ClientException catch (e) {
      throw AiException(AiErrorKind.network, e.message);
    } on FormatException catch (e) {
      throw AiException(AiErrorKind.malformed, 'json decode: ${e.message}');
    } finally {
      if (_http == null) client.close();
    }
  }

  AiCompletion _parseCompletion(Object? decoded, Duration latency) {
    if (decoded is! Map) {
      throw const AiException(AiErrorKind.malformed, 'response is not a map');
    }
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) {
      throw const AiException(AiErrorKind.malformed, 'no choices');
    }
    final message = (choices.first as Map)['message'];
    if (message is! Map) {
      throw const AiException(AiErrorKind.malformed, 'no message');
    }
    final content = message['content'];
    // 思考模式下 content 可能为空、文本落在 reasoning_content（官方文档 Turn 1.2 示例）。
    // 我们已关闭思考模式，但换用别家模型时仍可能触发，故做兜底。
    final reasoning = message['reasoning_content'];
    final text = (content is String && content.trim().isNotEmpty)
        ? content
        : (reasoning is String ? reasoning : '');
    if (text.trim().isEmpty) {
      throw const AiException(AiErrorKind.malformed, 'empty content');
    }
    final usage = decoded['usage'];
    var promptTokens = 0;
    var completionTokens = 0;
    if (usage is Map) {
      promptTokens = (usage['prompt_tokens'] as num?)?.toInt() ?? 0;
      completionTokens = (usage['completion_tokens'] as num?)?.toInt() ?? 0;
    }
    return AiCompletion(
      text: text,
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      latency: latency,
    );
  }
}
