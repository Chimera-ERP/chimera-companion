import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Receives MagicINFO S4 SOAP messages on one explicitly configured LAN address.
class S4Receiver {
  S4Receiver({this.upstreamTrust});

  static const path = '/MagicInfo/WSRMService';
  static const _maxBytes = 1024 * 1024;
  static const _deadline = Duration(seconds: 15);
  final SecurityContext? upstreamTrust;
  Future<void> _pending = Future.value();
  HttpServer? _server;
  Set<InternetAddress> _peers = {};
  Uri? _destination;
  final _active = <HttpClient>{};
  int? get boundPort => _server?.port;

  static bool _isLan(InternetAddress address) {
    if (address.type != InternetAddressType.IPv4) return false;
    final bytes = address.rawAddress;
    return address.isLoopback ||
        bytes[0] == 10 ||
        (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
        (bytes[0] == 192 && bytes[1] == 168) ||
        (bytes[0] == 169 && bytes[1] == 254);
  }

  Future<void> _serialize(Future<void> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.catchError((Object _) {});
    return result;
  }

  Future<void> configure({
    required InternetAddress bindAddress,
    required int port,
    required Set<InternetAddress> allowedPeers,
    required Uri locationOrigin,
  }) async {
    final peers = Set<InternetAddress>.unmodifiable(allowedPeers);
    if (!_isLan(bindAddress) || peers.isEmpty || !peers.every(_isLan)) {
      throw ArgumentError(
        'An explicit LAN interface and LAN peer addresses are required.',
      );
    }
    if (port < 0 ||
        port > 65535 ||
        locationOrigin.scheme != 'https' ||
        locationOrigin.host.isEmpty ||
        locationOrigin.port < 1 ||
        locationOrigin.port > 65535 ||
        locationOrigin.authority.contains('@') ||
        locationOrigin.hasQuery ||
        locationOrigin.hasFragment ||
        (locationOrigin.path.isNotEmpty && locationOrigin.path != '/')) {
      throw ArgumentError('Invalid listener port or HTTPS location origin.');
    }
    final target = locationOrigin.resolve(path);
    await _serialize(() async {
      final current = _server;
      final same =
          current != null &&
          current.address == bindAddress &&
          (current.port == port || (port == 0 && _requestedPort == 0));
      if (same &&
          _destination == target &&
          _peers.length == peers.length &&
          _peers.containsAll(peers)) {
        return;
      }
      // Bind first so a failed move leaves the previous configuration usable.
      final next = same ? current : await HttpServer.bind(bindAddress, port);
      _closeClients();
      _destination = target;
      _peers = peers;
      _requestedPort = port;
      _server = next;
      if (!same) {
        next.idleTimeout = _deadline;
        next.listen((request) => unawaited(_receive(next, request)));
        await current?.close(force: true);
      }
    });
  }

  int? _requestedPort;

  void _closeClients() {
    for (final client in _active) {
      client.close(force: true);
    }
    _active.clear();
  }

  Future<void> stop() => _serialize(() async {
    final current = _server;
    _server = null;
    _destination = null;
    _peers = {};
    _closeClients();
    await current?.close(force: true);
  });

  Future<void> _receive(HttpServer server, HttpRequest request) async {
    final response = request.response..persistentConnection = false;
    HttpClient? client;
    StreamIterator<List<int>>? body;
    try {
      if (_server != server ||
          !_peers.contains(request.connectionInfo?.remoteAddress)) {
        response.statusCode = HttpStatus.forbidden;
      } else if (request.uri.toString() != path) {
        response.statusCode = HttpStatus.notFound;
      } else if (request.method != 'POST') {
        response.headers.set(HttpHeaders.allowHeader, 'POST');
        response.statusCode = HttpStatus.methodNotAllowed;
      } else if (request.contentLength > _maxBytes) {
        response.statusCode = HttpStatus.requestEntityTooLarge;
      } else if (_active.length >= 8) {
        response.statusCode = HttpStatus.serviceUnavailable;
      } else {
        client = HttpClient(context: upstreamTrust)
          ..connectionTimeout = _deadline;
        _active.add(client);
        body = StreamIterator(request);
        final data = await _read(body, HttpStatus.requestEntityTooLarge)
            .timeout(
              _deadline,
              onTimeout: () => throw const _Rejected(HttpStatus.requestTimeout),
            );
        if (!_active.contains(client)) {
          throw const _Rejected(HttpStatus.serviceUnavailable);
        }
        final reply = await _forward(
          client,
          _destination!,
          request,
          data,
        ).timeout(_deadline);
        response.statusCode = reply.status;
        if (reply.contentType != null) {
          response.headers.set(
            HttpHeaders.contentTypeHeader,
            reply.contentType!,
          );
        }
        response.contentLength = reply.bytes.length;
        response.add(reply.bytes);
      }
    } on _Rejected catch (error) {
      response.statusCode = error.status;
    } on TimeoutException {
      response.statusCode = HttpStatus.gatewayTimeout;
    } catch (_) {
      response.statusCode = HttpStatus.badGateway;
    } finally {
      if (client != null) {
        client.close(force: true);
        _active.remove(client);
      }
      try {
        await response.close().timeout(_deadline);
      } catch (_) {
        // The peer or listener may already have disconnected.
      } finally {
        await body?.cancel();
      }
    }
  }

  Future<({int status, String? contentType, Uint8List bytes})> _forward(
    HttpClient client,
    Uri target,
    HttpRequest incoming,
    Uint8List bytes,
  ) async {
    final outgoing = await client.postUrl(target);
    outgoing.followRedirects = false;
    for (final name in [HttpHeaders.contentTypeHeader, 'soapaction']) {
      final value = incoming.headers.value(name);
      if (value != null) outgoing.headers.set(name, value);
    }
    outgoing.contentLength = bytes.length;
    outgoing.add(bytes);
    final reply = await outgoing.close();
    if (reply.statusCode >= 300 && reply.statusCode < 400 ||
        reply.contentLength > _maxBytes) {
      throw const _Rejected(HttpStatus.badGateway);
    }
    final body = StreamIterator(reply);
    try {
      return (
        status: reply.statusCode,
        contentType: reply.headers.value(HttpHeaders.contentTypeHeader),
        bytes: await _read(body, HttpStatus.badGateway),
      );
    } finally {
      await body.cancel();
    }
  }

  Future<Uint8List> _read(
    StreamIterator<List<int>> body,
    int errorStatus,
  ) async {
    final data = BytesBuilder(copy: false);
    while (await body.moveNext()) {
      final chunk = body.current;
      if (data.length + chunk.length > _maxBytes) {
        throw _Rejected(errorStatus);
      }
      data.add(chunk);
    }
    return data.takeBytes();
  }
}

class _Rejected implements Exception {
  const _Rejected(this.status);
  final int status;
}
