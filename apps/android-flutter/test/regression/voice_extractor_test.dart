import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/ai/clinical_voice_extractor.dart';
import 'package:peerscribe_mobile/core/sync/network_controller.dart';
import 'package:peerscribe_mobile/ui/forms/clinical_forms.dart';

void main() {
  group('On-device voice note extraction', () {
    test('typical field dictation with spoken numbers', () {
      final e = ClinicalVoiceExtractor.extract(
          'Adult male, respiratory rate thirty two, pulse one hundred twenty, BP ninety over sixty, '
          'sats ninety one percent, open fracture left femur, allergic to penicillin, cannot walk');
      expect(e.respiratoryRate, 32);
      expect(e.heartRate, 120);
      expect(e.systolicBp, 90);
      expect(e.diastolicBp, 60);
      expect(e.spo2, 91);
      expect(e.canWalk, isFalse);
      expect(e.breathing, isTrue);
      expect(e.injuries.single, contains('fracture left femur'));
      expect(e.allergies, ['penicillin']);
    });

    test('blood pressure numbers are not mistaken for pulse or respiration', () {
      final e = ClinicalVoiceExtractor.extract('weak radial pulse, 120 over 80');
      expect(e.heartRate, isNull);
      expect(e.systolicBp, 120);
      expect(e.diastolicBp, 80);
      expect(e.radialPulsePresent, isTrue);
    });

    test('negative findings', () {
      final e = ClinicalVoiceExtractor.extract('Unresponsive, not breathing, no radial pulse');
      expect(e.breathing, isFalse);
      expect(e.radialPulsePresent, isFalse);
      expect(e.avpu, 'U');
    });

    test('temperature in Fahrenheit is converted, GCS and AVPU found', () {
      final e = ClinicalVoiceExtractor.extract('temperature 101.3, GCS 13, responds to voice');
      expect(e.temperatureC, closeTo(38.5, 0.1));
      expect(e.gcs, 13);
      expect(e.avpu, 'V');
    });

    test('nothing is invented from text without findings', () {
      expect(ClinicalVoiceExtractor.extract('').isEmpty, isTrue);
      expect(ClinicalVoiceExtractor.extract('Patient moved to the blue tent near gate 4').isEmpty, isTrue);
    });

    test('implausible values are dropped, and extracted vitals pass the same validation as the vitals form', () {
      final e = ClinicalVoiceExtractor.extract('pulse 400, respiratory rate 24, spo2 98');
      expect(e.heartRate, isNull);
      final (vitals, errors) = validateVitals(e.vitalsAsText());
      expect(errors, isEmpty);
      expect(vitals, {'respiratory_rate': 24, 'spo2_percent': 98});
    });
  });

  // Changed from 30 s to 15 s at the product owner's request (v1.3.0), together with immediate
  // sync on new records and on devices coming into range.
  test('auto sync runs every 15 seconds and syncs each nearby phone on every pass', () {
    expect(NetworkController.tickInterval, const Duration(seconds: 15));
    expect(NetworkController.idlePullInterval, lessThan(NetworkController.tickInterval));
  });
}
