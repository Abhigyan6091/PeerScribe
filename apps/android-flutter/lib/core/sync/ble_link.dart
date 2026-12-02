import 'dart:async';

import 'package:flutter/services.dart';

import 'ble_framing.dart';

/// Raw frame transport implemented natively (GATT server + client) — see MainActivity.kt.
abstract class BleLinkPlatform {
  /// Connects as GATT client (if not already) and returns the usable ATT payload size.
  Future<int> connect(String address);
  Future<void> clientSend(String address, List<Uint8List> frames);
  Future<void> disconnect(String address);
  Future<void> serverSend(String device, List<Uint8List> frames);
  void setCallbacks({
    required void Function(String device, int attPayload, Uint8List frame) onServerFrame,
    required void Function(String address, Uint8List frame) onClientFrame,
    required void Function(String address) onClientDisconnected,
  });
}

class MethodChannelBleLinkPlatform implements BleLinkPlatform {
  static const MethodChannel _ch = MethodChannel('com.peerscribe.mesh/blelink');

  @override
  Future<int> connect(String address) async {
    final r = await _ch.invokeMethod<int>('connect', {'address': address});
    return r ?? 20;
  }

  @override
  Future<void> clientSend(String address, List<Uint8List> frames) =>
      _ch.invokeMethod('clientSend', {'address': address, 'frames': frames});

  @override
  Future<void> disconnect(String address) => _ch.invokeMethod('disconnect', {'address': address});

  @override
  Future<void> serverSend(String device, List<Uint8List> frames) =>
      _ch.invokeMethod('serverSend', {'device': device, 'frames': frames});

  @override
  void setCallbacks({
    required void Function(String, int, Uint8List) onServerFrame,
    required void Function(String, Uint8List) onClientFrame,
    required void Function(String) onClientDisconnected,
  }) {
    _ch.setMethodCallHandler((call) async {
      final a = Map<dynamic, dynamic>.from(call.arguments as Map);
      switch (call.method) {
        case 'onServerFrame':
          onServerFrame(a['device'] as String, (a['att'] as num?)?.toInt() ?? 20, a['data'] as Uint8List);
        case 'onClientFrame':
          onClientFrame(a['address'] as String, a['data'] as Uint8List);
        case 'onClientDisconnected':
          onClientDisconnected(a['address'] as String);
      }
      return null;
    });
  }
}

typedef BleRequestHandler = Future<(int, String)> Function(
    String method, String path, Map<String, String> headers, String body, String remoteId);

class BleLinkException implements Exception {
  final String message;
  BleLinkException(this.message);
  @override
  String toString() => 'BleLinkException: $message';
}

/// Request/response RPC over BLE frames. One outstanding request per remote device.
class BleLink {
  final BleLinkPlatform platform;
  BleRequestHandler? _handler;

  final Map<String, BleReassembler> _serverRx = {};
  final Map<String, int> _serverAtt = {};
  final Map<String, BleReassembler> _clientRx = {};
  final Map<String, int> _clientAtt = {};
  final Map<String, Completer<Uint8List>> _pending = {}; // key: "$address#$msgId"
  final Map<String, Future<void>> _locks = {};

  /// Counters for the diagnostics screen.
  int framesSent = 0;
  int framesReceived = 0;
  int bytesSent = 0;
  int bytesReceived = 0;

  BleLink(this.platform) {
    platform.setCallbacks(
      onServerFrame: _onServerFrame,
      onClientFrame: _onClientFrame,
      onClientDisconnected: _onClientDisconnected,
    );
  }

  void setRequestHandler(BleRequestHandler h) => _handler = h;

  // ----------------------------------------------------------------- server side

  void _onServerFrame(String device, int att, Uint8List frame) {
    framesReceived++;
    bytesReceived += frame.length;
    _serverAtt[device] = att;
    final done = (_serverRx[device] ??= BleReassembler()).add(frame);
    if (done == null) return;
    final (msgId, bytes) = done;
    unawaited(_serve(device, msgId, bytes));
  }

  Future<void> _serve(String device, int msgId, Uint8List bytes) async {
    final req = BleRpc.decodeRequest(bytes);
    int status;
    String body;
    if (req == null || _handler == null) {
      status = 400;
      body = '{"error":"Malformed BLE request"}';
    } else {
      try {
        (status, body) = await _handler!(req.method, req.path, req.headers, req.body, 'ble:$device');
      } catch (_) {
        status = 500;
        body = '{"error":"Internal error"}';
      }
    }
    final frames = BleFraming.split(msgId, BleRpc.encodeResponse(status, body), _serverAtt[device] ?? 20);
    try {
      await platform.serverSend(device, frames);
      framesSent += frames.length;
      bytesSent += frames.fold<int>(0, (s, f) => s + f.length);
    } catch (_) {
      // Client went away; it will retry.
    }
  }

  // ----------------------------------------------------------------- client side

  void _onClientFrame(String address, Uint8List frame) {
    framesReceived++;
    bytesReceived += frame.length;
    final done = (_clientRx[address] ??= BleReassembler()).add(frame);
    if (done == null) return;
    final (msgId, bytes) = done;
    _pending.remove('$address#$msgId')?.complete(bytes);
  }

  void _onClientDisconnected(String address) {
    _clientAtt.remove(address);
    _clientRx.remove(address)?.clear();
    final keys = _pending.keys.where((k) => k.startsWith('$address#')).toList();
    for (final k in keys) {
      _pending.remove(k)?.completeError(BleLinkException('Bluetooth link to $address dropped'));
    }
  }

  /// Sends one request to [address] and waits for its response.
  Future<(int, String)> request(
    String address,
    String method,
    String path,
    Map<String, String> headers,
    String body, {
    Duration timeout = const Duration(seconds: 60),
  }) {
    // Serialize requests per device (GATT allows one outstanding write chain).
    final prev = _locks[address] ?? Future<void>.value();
    final run = prev.catchError((_) {}).then((_) => _requestNow(address, method, path, headers, body, timeout));
    _locks[address] = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<(int, String)> _requestNow(
      String address, String method, String path, Map<String, String> headers, String body, Duration timeout) async {
    int att;
    try {
      att = _clientAtt[address] ??= await platform.connect(address).timeout(const Duration(seconds: 20));
    } catch (e) {
      throw BleLinkException('Could not connect over Bluetooth: $e');
    }
    final msgId = BleFraming.newMessageId();
    final key = '$address#$msgId';
    final completer = Completer<Uint8List>();
    // The link can drop while frames are still being written, failing the completer before it
    // is awaited; mark the error as handled here (it is still delivered to the await below).
    completer.future.ignore();
    _pending[key] = completer;
    final frames = BleFraming.split(msgId, BleRpc.encodeRequest(method, path, headers, body), att);
    try {
      await platform.clientSend(address, frames);
      framesSent += frames.length;
      bytesSent += frames.fold<int>(0, (s, f) => s + f.length);
      final bytes = await completer.future.timeout(timeout);
      final resp = BleRpc.decodeResponse(bytes);
      if (resp == null) throw BleLinkException('Malformed BLE response');
      return (resp.status, resp.body);
    } on TimeoutException {
      // The link is half-open (no reply): drop it so the next attempt starts a fresh connection.
      unawaited(disconnect(address));
      throw BleLinkException('Bluetooth request timed out');
    } catch (e) {
      if (e is BleLinkException) rethrow;
      throw BleLinkException('Bluetooth send failed: $e');
    } finally {
      _pending.remove(key);
    }
  }

  Future<void> disconnect(String address) async {
    _onClientDisconnected(address);
    try {
      await platform.disconnect(address);
    } catch (_) {}
  }
}
