import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

/// Splits messages into BLE-sized frames and reassembles them.
///
/// Frame layout (big-endian):
///   [0]      version (1)
///   [1..4]   message id (uint32)
///   [5..6]   frame index (uint16)
///   [7..8]   frame count (uint16)
///   [9..]    payload slice
///
/// Frames are written with GATT "write with response" / sent as notifications one at a time,
/// so they arrive in order on a single link, but the reassembler does not rely on that.
class BleFraming {
  static const int version = 1;
  static const int headerSize = 9;
  static const int maxMessageBytes = 4 * 1024 * 1024;
  static final Random _rnd = Random.secure();

  static int newMessageId() => _rnd.nextInt(0x7fffffff) + 1;

  /// [attPayload] is the usable ATT payload per frame (negotiated MTU - 3).
  static List<Uint8List> split(int messageId, List<int> message, int attPayload) {
    final chunk = max(1, attPayload - headerSize);
    final count = max(1, (message.length + chunk - 1) ~/ chunk);
    if (count > 0xffff) throw ArgumentError('Message too large for BLE framing');
    final frames = <Uint8List>[];
    for (var i = 0; i < count; i++) {
      final start = i * chunk;
      final end = min(message.length, start + chunk);
      final f = Uint8List(headerSize + (end - start));
      final bd = ByteData.sublistView(f);
      bd.setUint8(0, version);
      bd.setUint32(1, messageId);
      bd.setUint16(5, i);
      bd.setUint16(7, count);
      f.setRange(headerSize, f.length, message, start);
      frames.add(f);
    }
    return frames;
  }

  static ({int id, int index, int count, Uint8List payload})? parse(List<int> frame) {
    if (frame.length < headerSize) return null;
    final bytes = frame is Uint8List ? frame : Uint8List.fromList(frame);
    final bd = ByteData.sublistView(bytes);
    if (bd.getUint8(0) != version) return null;
    final count = bd.getUint16(7);
    final index = bd.getUint16(5);
    if (count == 0 || index >= count) return null;
    return (id: bd.getUint32(1), index: index, count: count, payload: Uint8List.sublistView(bytes, headerSize));
  }
}

/// Reassembles frames from one link (one remote device).
class BleReassembler {
  final Duration timeout;
  final Map<int, _Partial> _partials = {};
  BleReassembler({this.timeout = const Duration(seconds: 90)});

  /// Adds a frame; returns (messageId, message) when a message is complete.
  (int, Uint8List)? add(List<int> frame) {
    final now = DateTime.now();
    _partials.removeWhere((_, p) => now.difference(p.updated) > timeout);
    final f = BleFraming.parse(frame);
    if (f == null) return null;
    final p = _partials.putIfAbsent(f.id, () => _Partial(f.count));
    if (p.count != f.count) {
      _partials.remove(f.id);
      return null;
    }
    p.parts[f.index] = f.payload;
    p.bytes += f.payload.length;
    p.updated = now;
    if (p.bytes > BleFraming.maxMessageBytes) {
      _partials.remove(f.id);
      return null;
    }
    if (p.parts.length < p.count) return null;
    _partials.remove(f.id);
    final out = BytesBuilder(copy: false);
    for (var i = 0; i < p.count; i++) {
      final part = p.parts[i];
      if (part == null) return null;
      out.add(part);
    }
    return (f.id, out.toBytes());
  }

  void clear() => _partials.clear();
}

class _Partial {
  final int count;
  final Map<int, Uint8List> parts = {};
  int bytes = 0;
  DateTime updated = DateTime.now();
  _Partial(this.count);
}

/// RPC envelope carried over BLE: the same requests the HTTP server handles.
class BleRpc {
  static List<int> encodeRequest(String method, String path, Map<String, String> headers, String body) =>
      utf8.encode(jsonEncode({'m': method, 'p': path, 'h': headers, 'b': body}));

  static ({String method, String path, Map<String, String> headers, String body})? decodeRequest(List<int> bytes) {
    try {
      final m = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      return (
        method: m['m'] as String,
        path: m['p'] as String,
        headers: Map<String, String>.from((m['h'] as Map?) ?? const {}),
        body: m['b'] as String? ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  static List<int> encodeResponse(int status, String body) => utf8.encode(jsonEncode({'s': status, 'b': body}));

  static ({int status, String body})? decodeResponse(List<int> bytes) {
    try {
      final m = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      return (status: m['s'] as int, body: m['b'] as String? ?? '');
    } catch (_) {
      return null;
    }
  }
}
