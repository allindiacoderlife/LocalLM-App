import 'dart:collection';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:hive_flutter/hive_flutter.dart';

import '../../../core/constants.dart';
import '../../../core/utils/thought_parser.dart';

class TtsState {
  final bool autoReadAloud;
  final String? speakingMessageId;

  const TtsState({
    this.autoReadAloud = false,
    this.speakingMessageId,
  });

  bool get isSpeaking => speakingMessageId != null;

  TtsState copyWith({
    bool? autoReadAloud,
    String? speakingMessageId,
    bool clearSpeaking = false,
  }) {
    return TtsState(
      autoReadAloud: autoReadAloud ?? this.autoReadAloud,
      speakingMessageId:
          clearSpeaking ? null : (speakingMessageId ?? this.speakingMessageId),
    );
  }
}

class TtsNotifier extends StateNotifier<TtsState> {
  static const String _keyAutoReadAloud = 'auto_read_aloud';

  final FlutterTts _tts = FlutterTts();
  final Queue<String> _queue = Queue<String>();
  Future<void>? _initFuture;
  bool _isDraining = false;
  String? _streamMessageId;
  int _spokenOffset = 0;

  TtsNotifier() : super(_initialState()) {
    _ensureInit();
  }

  static TtsState _initialState() {
    try {
      final box = Hive.box(AppConstants.settingsBox);
      final enabled =
          box.get(_keyAutoReadAloud, defaultValue: false) as bool? ?? false;
      return TtsState(autoReadAloud: enabled);
    } catch (_) {
      return const TtsState();
    }
  }

  Future<void> _ensureInit() {
    return _initFuture ??= _doInit();
  }

  Future<void> _doInit() async {
    try {
      await _tts.awaitSpeakCompletion(true);
      await _tts.setQueueMode(0); // QUEUE_FLUSH
      await _tts.setVolume(1.0);
      await _tts.setSpeechRate(0.5);
      await _tts.setPitch(1.0);

      // Use en-US if available; otherwise keep the device's default TTS locale.
      try {
        final hasEnUs = await _tts.isLanguageAvailable('en-US');
        if (hasEnUs == true) {
          await _tts.setLanguage('en-US');
        }
      } catch (e) {
        debugPrint('[TTS] language check skipped: $e');
      }

      _tts.setErrorHandler((msg) {
        debugPrint('[TTS] error: $msg');
        _queue.clear();
        _streamMessageId = null;
        if (mounted) {
          state = state.copyWith(clearSpeaking: true);
        }
      });

      _tts.setCancelHandler(() {
        debugPrint('[TTS] cancelled');
      });
    } catch (e) {
      debugPrint('[TTS] init error: $e');
    }
  }

  Future<void> toggleAutoReadAloud() async {
    final next = !state.autoReadAloud;
    state = state.copyWith(autoReadAloud: next);
    try {
      await Hive.box(AppConstants.settingsBox).put(_keyAutoReadAloud, next);
    } catch (_) {}
    if (!next) {
      await stop();
    }
  }

  String _cleanForSpeech(String raw) {
    final answer = ThoughtParser.parse(raw).response;
    return answer
        .replaceAll(RegExp(r'```[\s\S]*?```'), ' code block ')
        .replaceAll(RegExp(r'`([^`]*)`'), r'$1')
        .replaceAll(RegExp(r'[*_~#>]'), '')
        .replaceAll(RegExp(r'\[([^\]]+)\]\([^\)]+\)'), r'$1')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  void _enqueueSentences(String text) {
    final boundary = RegExp(r'[.!?\n]+(?:\s|$)');
    int lastEnd = 0;
    for (final match in boundary.allMatches(text)) {
      final sentence = text.substring(lastEnd, match.end).trim();
      if (sentence.isNotEmpty) {
        _queue.add(sentence);
      }
      lastEnd = match.end;
    }
    if (lastEnd < text.length) {
      final tail = text.substring(lastEnd).trim();
      if (tail.isNotEmpty) {
        _queue.add(tail);
      }
    }
  }

  Future<void> speakMessage(String messageId, String rawContent) async {
    if (state.speakingMessageId == messageId) {
      await stop();
      return;
    }
    await stop();
    await _ensureInit();

    final clean = _cleanForSpeech(rawContent);
    if (clean.isEmpty) return;

    state = state.copyWith(speakingMessageId: messageId);
    _enqueueSentences(clean);
    _drainQueue();
  }

  void startStream(String messageId) {
    if (!state.autoReadAloud) return;
    _queue.clear();
    _streamMessageId = messageId;
    _spokenOffset = 0;
    state = state.copyWith(speakingMessageId: messageId);
  }

  void feedStreamText(String messageId, String fullRawContent) {
    if (!state.autoReadAloud || _streamMessageId != messageId) return;
    final clean = _cleanForSpeech(fullRawContent);
    if (clean.length <= _spokenOffset) return;

    final remaining = clean.substring(_spokenOffset);
    final boundary = RegExp(r'[.!?\n]+(?:\s|$)');
    int lastEnd = 0;
    for (final match in boundary.allMatches(remaining)) {
      final sentence = remaining.substring(lastEnd, match.end).trim();
      if (sentence.isNotEmpty) {
        _queue.add(sentence);
      }
      lastEnd = match.end;
    }

    if (lastEnd > 0) {
      _spokenOffset += lastEnd;
      _drainQueue();
    }
  }

  void finishStream(String messageId, String fullRawContent) {
    if (!state.autoReadAloud || _streamMessageId != messageId) return;
    final clean = _cleanForSpeech(fullRawContent);
    if (clean.length > _spokenOffset) {
      final tail = clean.substring(_spokenOffset).trim();
      if (tail.isNotEmpty) {
        _queue.add(tail);
      }
      _spokenOffset = clean.length;
    }
    _streamMessageId = null;
    if (_queue.isEmpty && !_isDraining) {
      state = state.copyWith(clearSpeaking: true);
    } else {
      _drainQueue();
    }
  }

  Future<void> _drainQueue() async {
    if (_isDraining) return;
    _isDraining = true;
    await _ensureInit();

    try {
      while (_queue.isNotEmpty) {
        if (state.speakingMessageId == null) break;
        final next = _queue.removeFirst();
        if (next.isEmpty) continue;
        final res = await _tts.speak(next);
        debugPrint('[TTS] speak("$next") -> $res');
        if (res != 1) break;
      }
    } catch (e) {
      debugPrint('[TTS] speak exception: $e');
    } finally {
      _isDraining = false;
      if (_queue.isEmpty && _streamMessageId == null && mounted) {
        state = state.copyWith(clearSpeaking: true);
      }
    }
  }

  Future<void> stop() async {
    _queue.clear();
    _streamMessageId = null;
    _spokenOffset = 0;
    if (mounted) {
      state = state.copyWith(clearSpeaking: true);
    }
    try {
      await _ensureInit();
      await _tts.stop();
    } catch (_) {}
  }

  @override
  void dispose() {
    _tts.stop();
    super.dispose();
  }
}

final ttsProvider = StateNotifierProvider<TtsNotifier, TtsState>((ref) {
  return TtsNotifier();
});
