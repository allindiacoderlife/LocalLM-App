import 'package:flutter/services.dart';

/// Controller for on-device Stable Diffusion image generation via stable-diffusion.cpp.
class StableDiffusionController {
  static const MethodChannel _channel =
      MethodChannel('com.write4me/stable_diffusion');

  Future<void> loadModel({
    required String modelPath,
    int threads = 4,
  }) async {
    await _channel.invokeMethod<void>('loadImageModel', {
      'modelPath': modelPath,
      'threads': threads,
    });
  }

  Future<String> generateImage({
    required String prompt,
    required String outputPath,
    String negativePrompt = '',
    int width = 512,
    int height = 512,
    int steps = 20,
    int seed = -1,
    double cfgScale = 7.0,
  }) async {
    final result = await _channel.invokeMethod<String>('generateImage', {
      'prompt': prompt,
      'negativePrompt': negativePrompt,
      'outputPath': outputPath,
      'width': width,
      'height': height,
      'steps': steps,
      'seed': seed,
      'cfgScale': cfgScale,
    });
    return result ?? outputPath;
  }

  Future<void> stopGeneration() async {
    await _channel.invokeMethod<void>('stopImageGeneration');
  }

  Future<void> dispose() async {
    await _channel.invokeMethod<void>('freeImageModel');
  }
}
