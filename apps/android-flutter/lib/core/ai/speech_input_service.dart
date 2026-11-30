import 'dart:async';

import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import '../platform/permissions_service.dart';

enum SpeechAvailability { available, permissionDenied, notSupported, error }

class SpeechResult {
  final String text;
  final double? confidence;
  final bool isFinal;
  const SpeechResult(this.text, this.confidence, this.isFinal);
}

/// Real speech-to-text via the platform recognizer (Android SpeechRecognizer) — replaces the
/// fabricated "offline Whisper" (PS-003).
///
/// Whether recognition works offline depends on the device having an offline language pack;
/// the service reports what the platform says and never invents a transcript. The recognised
/// text only pre-fills an editable field; the clinician must review and commit it.
class SpeechInputService {
  static final SpeechInputService _instance = SpeechInputService._internal();
  factory SpeechInputService() => _instance;
  SpeechInputService._internal();

  final SpeechToText _stt = SpeechToText();
  bool _initialized = false;
  String? lastError;

  bool get isListening => _stt.isListening;

  Future<SpeechAvailability> initialize() async {
    final perm = await PermissionsService().request(AppCapability.microphone);
    if (perm != CapabilityState.granted) return SpeechAvailability.permissionDenied;
    if (_initialized) return SpeechAvailability.available;
    try {
      _initialized = await _stt.initialize(
        onError: (e) => lastError = e.errorMsg,
        debugLogging: false,
      );
      return _initialized ? SpeechAvailability.available : SpeechAvailability.notSupported;
    } catch (e) {
      lastError = e.toString();
      return SpeechAvailability.error;
    }
  }

  /// Starts listening; partial and final results are delivered to [onResult].
  Future<void> listen(void Function(SpeechResult) onResult, {Duration listenFor = const Duration(seconds: 60)}) async {
    if (!_initialized) return;
    await _stt.listen(
      onResult: (SpeechRecognitionResult r) {
        onResult(SpeechResult(
          r.recognizedWords,
          r.hasConfidenceRating && r.confidence > 0 ? r.confidence : null,
          r.finalResult,
        ));
      },
      listenOptions: SpeechListenOptions(
        partialResults: true,
        cancelOnError: true,
        listenFor: listenFor,
        pauseFor: const Duration(seconds: 5),
      ),
    );
  }

  Future<void> stop() async {
    if (_stt.isListening) await _stt.stop();
  }
}
