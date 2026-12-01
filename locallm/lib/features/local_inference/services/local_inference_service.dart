import 'dart:async';
import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart';
import 'package:path_provider/path_provider.dart';

class LocalInferenceState {
  final bool isModelLoaded;
  final bool isImageModelLoaded;
  final bool isLoadingModel;
  final bool isGenerating;
  final String? loadedModelName;
  final String? loadedModelPath;
  final String? loadedImageModelName;
  final String? loadedImageModelPath;
  final String? loadingModelName;
  final double? loadingModelSizeMb;
  final double tokensPerSecond;
  final int totalTokensGenerated;
  final String? error;

  LocalInferenceState({
    this.isModelLoaded = false,
    this.isImageModelLoaded = false,
    this.isLoadingModel = false,
    this.isGenerating = false,
    this.loadedModelName,
    this.loadedModelPath,
    this.loadedImageModelName,
    this.loadedImageModelPath,
    this.loadingModelName,
    this.loadingModelSizeMb,
    this.tokensPerSecond = 0.0,
    this.totalTokensGenerated = 0,
    this.error,
  });

  LocalInferenceState copyWith({
    bool? isModelLoaded,
    bool? isImageModelLoaded,
    bool? isLoadingModel,
    bool? isGenerating,
    String? loadedModelName,
    String? loadedModelPath,
    String? loadedImageModelName,
    String? loadedImageModelPath,
    String? loadingModelName,
    double? loadingModelSizeMb,
    double? tokensPerSecond,
    int? totalTokensGenerated,
    String? error,
    bool clearError = false,
    bool clearModel = false,
    bool clearImageModel = false,
    bool clearLoading = false,
  }) {
    return LocalInferenceState(
      isModelLoaded: clearModel ? false : (isModelLoaded ?? this.isModelLoaded),
      isImageModelLoaded:
          clearImageModel ? false : (isImageModelLoaded ?? this.isImageModelLoaded),
      isLoadingModel: isLoadingModel ?? this.isLoadingModel,
      isGenerating: isGenerating ?? this.isGenerating,
      loadedModelName: clearModel ? null : (loadedModelName ?? this.loadedModelName),
      loadedModelPath: clearModel ? null : (loadedModelPath ?? this.loadedModelPath),
      loadedImageModelName:
          clearImageModel ? null : (loadedImageModelName ?? this.loadedImageModelName),
      loadedImageModelPath:
          clearImageModel ? null : (loadedImageModelPath ?? this.loadedImageModelPath),
      loadingModelName: clearLoading ? null : (loadingModelName ?? this.loadingModelName),
      loadingModelSizeMb: clearLoading ? null : (loadingModelSizeMb ?? this.loadingModelSizeMb),
      tokensPerSecond: tokensPerSecond ?? this.tokensPerSecond,
      totalTokensGenerated: totalTokensGenerated ?? this.totalTokensGenerated,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class LocalInferenceNotifier extends StateNotifier<LocalInferenceState> {
  LlamaController? _controller;
  StableDiffusionController? _sdController;
  StreamSubscription<String>? _generationSub;

  LocalInferenceNotifier() : super(LocalInferenceState());

  bool get isSupported => Platform.isAndroid;

  Future<void> loadModel({
    required String modelPath,
    required String modelName,
    int contextSize = 512,
    int threads = 4,
    List<ClusterWorker>? clusterWorkers,
  }) async {
    if (!isSupported) {
      state = state.copyWith(error: 'Local GGUF inference is supported on Android.');
      return;
    }

    double? fileSizeMb;
    try {
      final f = File(modelPath);
      if (f.existsSync()) {
        fileSizeMb = f.lengthSync() / (1024 * 1024);
      }
    } catch (_) {}

    state = state.copyWith(
      isLoadingModel: true,
      loadingModelName: modelName,
      loadingModelSizeMb: fileSizeMb,
      clearError: true,
    );

    try {
      if (_controller != null) {
        await _controller!.dispose();
      }

      _controller = LlamaController();

      // Configure generation & loading
      await _controller!.loadModel(
        modelPath: modelPath,
        contextSize: contextSize,
        threads: threads,
      );

      state = state.copyWith(
        isModelLoaded: true,
        isLoadingModel: false,
        loadedModelName: modelName,
        loadedModelPath: modelPath,
        clearLoading: true,
      );
    } catch (e) {
      state = state.copyWith(
        isLoadingModel: false,
        clearLoading: true,
        error: 'Failed to load model: $e',
      );
    }
  }

  Stream<String> streamGenerate({
    required String prompt,
    String? systemPrompt,
    double temperature = 0.7,
    int maxTokens = 1024,
  }) async* {
    if (_controller == null || !state.isModelLoaded) {
      throw Exception('No local model loaded. Please load a GGUF model first.');
    }

    state = state.copyWith(isGenerating: true, clearError: true);
    final startTime = DateTime.now();
    int tokenCount = 0;

    final controller = StreamController<String>();

    String formattedPrompt = prompt;
    if (systemPrompt != null && systemPrompt.isNotEmpty) {
      formattedPrompt = '<|im_start|>system\n$systemPrompt<|im_end|>\n<|im_start|>user\n$prompt<|im_end|>\n<|im_start|>assistant\n';
    }

    try {
      _generationSub = _controller!
          .generate(
            prompt: formattedPrompt,
            temperature: temperature,
            maxTokens: maxTokens,
          )
          .listen(
        (token) {
          tokenCount++;
          final elapsed = DateTime.now().difference(startTime).inMilliseconds / 1000.0;
          if (elapsed > 0) {
            state = state.copyWith(
              tokensPerSecond: tokenCount / elapsed,
              totalTokensGenerated: tokenCount,
            );
          }
          controller.add(token);
        },
        onError: (err) {
          controller.addError(err);
          state = state.copyWith(isGenerating: false, error: err.toString());
        },
        onDone: () {
          controller.close();
          state = state.copyWith(isGenerating: false);
        },
      );

      yield* controller.stream;
    } catch (e) {
      state = state.copyWith(isGenerating: false, error: e.toString());
      rethrow;
    }
  }

  Future<void> stopGeneration() async {
    await _generationSub?.cancel();
    _generationSub = null;
    if (_controller != null) {
      await _controller!.stop();
    }
    if (_sdController != null && state.isImageModelLoaded) {
      await _sdController!.stopGeneration();
    }
    state = state.copyWith(isGenerating: false);
  }

  Future<void> loadImageModel({
    required String modelPath,
    required String modelName,
    int threads = 4,
  }) async {
    if (!isSupported) {
      state = state.copyWith(
          error: 'Local Stable Diffusion is supported on Android.');
      return;
    }

    double? fileSizeMb;
    try {
      final f = File(modelPath);
      if (f.existsSync()) {
        fileSizeMb = f.lengthSync() / (1024 * 1024);
      }
    } catch (_) {}

    state = state.copyWith(
      isLoadingModel: true,
      loadingModelName: modelName,
      loadingModelSizeMb: fileSizeMb,
      clearError: true,
    );

    try {
      _sdController ??= StableDiffusionController();
      await _sdController!.loadModel(modelPath: modelPath, threads: threads);
      state = state.copyWith(
        isImageModelLoaded: true,
        isLoadingModel: false,
        loadedImageModelName: modelName,
        loadedImageModelPath: modelPath,
        clearLoading: true,
      );
    } catch (e) {
      state = state.copyWith(
        isLoadingModel: false,
        clearLoading: true,
        error: 'Failed to load image model: $e',
      );
    }
  }

  Future<String> generateImage({
    required String prompt,
    String negativePrompt = '',
    int width = 512,
    int height = 512,
    int steps = 12,
  }) async {
    if (_sdController == null || !state.isImageModelLoaded) {
      throw Exception(
          'No local image model loaded. Load an Image GGUF model first.');
    }

    state = state.copyWith(isGenerating: true, clearError: true);
    try {
      final docDir = await getApplicationDocumentsDirectory();
      final outDir = Directory('${docDir.path}/generated_images');
      if (!await outDir.exists()) {
        await outDir.create(recursive: true);
      }
      final outPath =
          '${outDir.path}/local_sd_${DateTime.now().millisecondsSinceEpoch}.png';

      final savedPath = await _sdController!.generateImage(
        prompt: prompt,
        negativePrompt: negativePrompt,
        outputPath: outPath,
        width: width,
        height: height,
        steps: steps,
      );
      state = state.copyWith(isGenerating: false);
      return savedPath;
    } catch (e) {
      state = state.copyWith(isGenerating: false, error: e.toString());
      rethrow;
    }
  }

  Future<void> unloadImageModel() async {
    if (_sdController != null) {
      await _sdController!.dispose();
    }
    state = state.copyWith(clearImageModel: true);
  }

  Future<void> unloadModel() async {
    await stopGeneration();
    if (_controller != null) {
      await _controller!.dispose();
      _controller = null;
    }
    state = state.copyWith(clearModel: true);
  }

  @override
  void dispose() {
    _controller?.dispose();
    _sdController?.dispose();
    super.dispose();
  }
}

final localInferenceProvider =
    StateNotifierProvider<LocalInferenceNotifier, LocalInferenceState>((ref) {
  return LocalInferenceNotifier();
});
