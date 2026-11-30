import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:image_picker/image_picker.dart';

import '../platform/permissions_service.dart';

/// Largest JPEG accepted for inline sync (keeps one event well under the 2 MB request limit
/// after base64 + encryption).
const int maxPhotoBytes = 700 * 1024;

class TacticalPhotoCapture {
  final String photoId;
  final String photoType;
  final String caption;
  final String mimeType;
  final int fileSizeBytes;
  final String sha256Checksum;
  final String imageBase64;
  final String capturedAtUtc;
  final String source; // 'DEVICE_CAMERA'

  const TacticalPhotoCapture({
    required this.photoId,
    required this.photoType,
    required this.caption,
    this.mimeType = 'image/jpeg',
    required this.fileSizeBytes,
    required this.sha256Checksum,
    required this.imageBase64,
    required this.capturedAtUtc,
    this.source = 'DEVICE_CAMERA',
  });

  /// Builds the PHOTO_ATTACHED payload. Only real camera captures reach this point.
  Map<String, dynamic> toPayload() => {
        'photo_id': photoId,
        'photo_type': photoType,
        'caption': caption,
        'mime_type': mimeType,
        'file_size_bytes': fileSizeBytes,
        'sha256_checksum': sha256Checksum,
        'image_base64': imageBase64,
        'captured_at_utc': capturedAtUtc,
        'source': source,
      };

  static TacticalPhotoCapture fromJpegBytes(Uint8List bytes, {required String photoType, required String caption}) {
    final digest = sha256.convert(bytes).toString();
    return TacticalPhotoCapture(
      photoId: 'photo_${digest.substring(0, 20)}',
      photoType: photoType,
      caption: caption,
      fileSizeBytes: bytes.length,
      sha256Checksum: digest,
      imageBase64: base64Encode(bytes),
      capturedAtUtc: DateTime.now().toUtc().toIso8601String(),
    );
  }
}

enum CaptureStatus { captured, cancelled, permissionDenied, tooLarge, unavailable }

class CaptureOutcome {
  final CaptureStatus status;
  final TacticalPhotoCapture? photo;
  final String? message;
  const CaptureOutcome(this.status, {this.photo, this.message});
}

/// Real device camera capture via image_picker (PS-016). There is no synthetic fallback: if
/// the camera is unavailable or denied the caller gets that status and nothing is attached.
class CameraPhotoService {
  static final CameraPhotoService _instance = CameraPhotoService._internal();
  factory CameraPhotoService() => _instance;
  CameraPhotoService._internal();

  final ImagePicker _picker = ImagePicker();

  Future<CaptureOutcome> capture({required String photoType, required String caption}) async {
    final perm = await PermissionsService().request(AppCapability.camera);
    if (perm != CapabilityState.granted) {
      return const CaptureOutcome(CaptureStatus.permissionDenied, message: 'Camera permission not granted');
    }
    try {
      final desktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;
      final file = await _picker.pickImage(
        // A laptop has no wound camera: choose a photo file instead.
        source: desktop ? ImageSource.gallery : ImageSource.camera,
        maxWidth: 1280,
        maxHeight: 1280,
        imageQuality: 70,
        preferredCameraDevice: CameraDevice.rear,
      );
      if (file == null) return const CaptureOutcome(CaptureStatus.cancelled);
      final bytes = await file.readAsBytes();
      if (bytes.length > maxPhotoBytes) {
        return CaptureOutcome(CaptureStatus.tooLarge,
            message: 'Photo is ${(bytes.length / 1024).round()} KB; limit is ${maxPhotoBytes ~/ 1024} KB');
      }
      return CaptureOutcome(CaptureStatus.captured,
          photo: TacticalPhotoCapture.fromJpegBytes(bytes, photoType: photoType, caption: caption));
    } catch (e) {
      return CaptureOutcome(CaptureStatus.unavailable, message: 'Camera unavailable on this device');
    }
  }
}
