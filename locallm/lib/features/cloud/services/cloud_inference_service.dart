import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import '../../chat/models/chat_message.dart';

enum CloudProvider {
  openAi,
  gemini,
  deepSeek,
  anthropic,
  openRouter,
}

class CloudInferenceService {
  final http.Client _client = http.Client();

  /// Streams token-by-token responses from the selected provider.
  Stream<String> streamChat({
    required CloudProvider provider,
    required String apiKey,
    required String model,
    required List<ChatMessage> history,
    required String prompt,
    String? systemPrompt,
  }) async* {
    switch (provider) {
      case CloudProvider.openAi:
      case CloudProvider.deepSeek:
      case CloudProvider.openRouter:
        yield* _streamOpenAiCompatible(
          provider: provider,
          apiKey: apiKey,
          model: model,
          history: history,
          prompt: prompt,
          systemPrompt: systemPrompt,
        );
        break;
      case CloudProvider.gemini:
        yield* _streamGemini(
          apiKey: apiKey,
          model: model,
          history: history,
          prompt: prompt,
          systemPrompt: systemPrompt,
        );
        break;
      case CloudProvider.anthropic:
        yield* _streamAnthropic(
          apiKey: apiKey,
          model: model,
          history: history,
          prompt: prompt,
          systemPrompt: systemPrompt,
        );
        break;
    }
  }

  Stream<String> _streamOpenAiCompatible({
    required CloudProvider provider,
    required String apiKey,
    required String model,
    required List<ChatMessage> history,
    required String prompt,
    String? systemPrompt,
  }) async* {
    String url = 'https://api.openai.com/v1/chat/completions';
    if (provider == CloudProvider.deepSeek) {
      url = 'https://api.deepseek.com/chat/completions';
    } else if (provider == CloudProvider.openRouter) {
      url = 'https://openrouter.ai/api/v1/chat/completions';
    }

    final messages = <Map<String, String>>[];
    if (systemPrompt != null && systemPrompt.isNotEmpty) {
      messages.add({'role': 'system', 'content': systemPrompt});
    }
    for (final msg in history) {
      messages.add({'role': msg.role, 'content': msg.content});
    }
    messages.add({'role': 'user', 'content': prompt});

    final request = http.Request('POST', Uri.parse(url));
    request.headers.addAll({
      'Content-Type': 'application/json',
      'Authorization': 'Bearer $apiKey',
    });
    request.body = jsonEncode({
      'model': model,
      'messages': messages,
      'stream': true,
    });

    final response = await _client.send(request);
    if (response.statusCode != 200) {
      final errorBody = await response.stream.bytesToString();
      throw Exception('API error (${response.statusCode}): $errorBody');
    }

    final lines = response.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter());

    await for (final line in lines) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('data: ')) continue;
      final data = trimmed.substring(6).trim();
      if (data == '[DONE]') break;

      try {
        final decoded = jsonDecode(data) as Map<String, dynamic>;
        final choices = decoded['choices'] as List<dynamic>?;
        if (choices != null && choices.isNotEmpty) {
          final delta = choices[0]['delta'] as Map<String, dynamic>?;
          // Support standard content or DeepSeek reasoning_content
          final reasoning = delta?['reasoning_content'] as String?;
          final content = delta?['content'] as String?;

          if (reasoning != null && reasoning.isNotEmpty) {
            yield '<think>$reasoning';
          }
          if (content != null && content.isNotEmpty) {
            yield content;
          }
        }
      } catch (_) {}
    }
  }

  Stream<String> _streamGemini({
    required String apiKey,
    required String model,
    required List<ChatMessage> history,
    required String prompt,
    String? systemPrompt,
  }) async* {
    final cleanModel = model.replaceAll('models/', '');
    final url =
        'https://generativelanguage.googleapis.com/v1beta/models/$cleanModel:streamGenerateContent?alt=sse&key=$apiKey';

    final contents = <Map<String, dynamic>>[];
    for (final msg in history) {
      contents.add({
        'role': msg.role == 'assistant' ? 'model' : 'user',
        'parts': [{'text': msg.content}],
      });
    }
    contents.add({
      'role': 'user',
      'parts': [{'text': prompt}],
    });

    final body = <String, dynamic>{'contents': contents};
    if (systemPrompt != null && systemPrompt.isNotEmpty) {
      body['systemInstruction'] = {
        'parts': [{'text': systemPrompt}],
      };
    }

    final request = http.Request('POST', Uri.parse(url));
    request.headers['Content-Type'] = 'application/json';
    request.body = jsonEncode(body);

    final response = await _client.send(request);
    if (response.statusCode != 200) {
      final errorBody = await response.stream.bytesToString();
      throw Exception('Gemini error (${response.statusCode}): $errorBody');
    }

    final lines = response.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter());

    await for (final line in lines) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('data: ')) continue;
      final data = trimmed.substring(6).trim();
      try {
        final decoded = jsonDecode(data) as Map<String, dynamic>;
        final candidates = decoded['candidates'] as List<dynamic>?;
        if (candidates != null && candidates.isNotEmpty) {
          final parts = candidates[0]['content']?['parts'] as List<dynamic>?;
          if (parts != null && parts.isNotEmpty) {
            final text = parts[0]['text'] as String?;
            if (text != null) yield text;
          }
        }
      } catch (_) {}
    }
  }

  Stream<String> _streamAnthropic({
    required String apiKey,
    required String model,
    required List<ChatMessage> history,
    required String prompt,
    String? systemPrompt,
  }) async* {
    const url = 'https://api.anthropic.com/v1/messages';
    final messages = <Map<String, String>>[];
    for (final msg in history) {
      messages.add({'role': msg.role, 'content': msg.content});
    }
    messages.add({'role': 'user', 'content': prompt});

    final body = <String, dynamic>{
      'model': model,
      'messages': messages,
      'max_tokens': 4096,
      'stream': true,
    };
    if (systemPrompt != null && systemPrompt.isNotEmpty) {
      body['system'] = systemPrompt;
    }

    final request = http.Request('POST', Uri.parse(url));
    request.headers.addAll({
      'Content-Type': 'application/json',
      'x-api-key': apiKey,
      'anthropic-version': '2023-06-01',
    });
    request.body = jsonEncode(body);

    final response = await _client.send(request);
    if (response.statusCode != 200) {
      final errorBody = await response.stream.bytesToString();
      throw Exception('Claude error (${response.statusCode}): $errorBody');
    }

    final lines = response.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter());

    await for (final line in lines) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('data: ')) continue;
      final data = trimmed.substring(6).trim();
      try {
        final decoded = jsonDecode(data) as Map<String, dynamic>;
        if (decoded['type'] == 'content_block_delta') {
          final text = decoded['delta']?['text'] as String?;
          if (text != null) yield text;
        }
      } catch (_) {}
    }
  }

  /// Generates an image via Cloud API (OpenAI DALL-E 3 or Gemini Imagen 3)
  /// and saves it as a PNG file in the app documents directory.
  Future<String> generateImage({
    required CloudProvider provider,
    required String apiKey,
    required String prompt,
  }) async {
    final docDir = await getApplicationDocumentsDirectory();
    final outDir = Directory('${docDir.path}/generated_images');
    if (!await outDir.exists()) {
      await outDir.create(recursive: true);
    }
    final outFile = File(
      '${outDir.path}/cloud_img_${DateTime.now().millisecondsSinceEpoch}.png',
    );

    if (provider == CloudProvider.openAi) {
      final response = await _client.post(
        Uri.parse('https://api.openai.com/v1/images/generations'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $apiKey',
        },
        body: jsonEncode({
          'model': 'dall-e-3',
          'prompt': prompt,
          'n': 1,
          'size': '1024x1024',
          'response_format': 'b64_json',
        }),
      );
      if (response.statusCode != 200) {
        throw Exception('OpenAI Image Error ${response.statusCode}: ${response.body}');
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final b64 = (data['data'] as List?)?.first?['b64_json'] as String?;
      if (b64 == null || b64.isEmpty) {
        throw Exception('OpenAI returned an empty image payload.');
      }
      await outFile.writeAsBytes(base64Decode(b64));
      return outFile.path;
    }

    if (provider == CloudProvider.gemini) {
      final url = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/imagen-3.0-generate-002:predict?key=$apiKey',
      );
      final response = await _client.post(
        url,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'instances': [
            {'prompt': prompt},
          ],
          'parameters': {
            'sampleCount': 1,
            'aspectRatio': '1:1',
          },
        }),
      );
      if (response.statusCode != 200) {
        throw Exception('Gemini Imagen Error ${response.statusCode}: ${response.body}');
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final predictions = data['predictions'] as List?;
      final b64 = predictions?.first?['bytesBase64Encoded'] as String?;
      if (b64 == null || b64.isEmpty) {
        throw Exception('Gemini Imagen returned an empty image payload.');
      }
      await outFile.writeAsBytes(base64Decode(b64));
      return outFile.path;
    }

    throw Exception(
      'Image generation is supported on OpenAI, Gemini, or Offline Local SD models.',
    );
  }
}
