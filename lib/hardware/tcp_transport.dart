import 'dart:async';
import 'dart:io';
import 'connection.dart';

abstract interface class ByteSession {
  Future<List<int>> exchange(
    List<int> request,
    int? Function(List<int>) frameLength,
  );
  Future<void> close();
}

/// Supports the manufacturer's long BMP transfer on the same connection.
/// A prefix has no reply; only the final segment completes the exchange.
abstract interface class FiscalStreamSession implements ByteSession {
  Future<void> writePrefix(List<int> bytes);
}

/// Long PC-storage report: one request, a progress-based idle deadline and
/// a hard overall deadline below the POS request timeout.
abstract interface class ReportByteSession implements ByteSession {
  static const idle = Duration(seconds: 25);
  static const total = Duration(seconds: 70);
  Future<List<int>> exchangeReport(
    List<int> request,
    int? Function(List<int>) frameLength,
  );
}

typedef SessionFactory = Future<ByteSession> Function(FiscalEndpoint endpoint);

/// One command in flight, bounded buffering and no automatic retry. The caller
/// treats any lost response after dispatch as an unknown hardware outcome.
class TcpByteSession implements FiscalStreamSession, ReportByteSession {
  TcpByteSession._(this._socket, this._replyTimeout) {
    _subscription = _socket.listen(
      (bytes) {
        _buffer.addAll(bytes);
        if (bytes.isNotEmpty) _reportProgress?.call();
        if (_buffer.length > 65536) {
          _fail(const FormatException('Hardware response too large'));
          return;
        }
        _notify();
      },
      onError: _fail,
      onDone: () => _fail(const SocketException('Hardware disconnected')),
    );
  }
  final Socket _socket;
  final Duration _replyTimeout;
  late final StreamSubscription<List<int>> _subscription;
  final List<int> _buffer = [];
  Completer<List<int>>? _pending;
  int? Function(List<int>)? _length;
  Object? _failure;
  void Function()? _reportProgress;
  static Future<ByteSession> connect(LanEndpoint endpoint) async =>
      connectWithTimeouts(endpoint);

  static Future<ByteSession> connectWithTimeouts(
    LanEndpoint endpoint, {
    Duration connectTimeout = const Duration(seconds: 5),
    Duration replyTimeout = const Duration(seconds: 15),
  }) async => TcpByteSession._(
    await Socket.connect(endpoint.host, endpoint.port, timeout: connectTimeout),
    replyTimeout,
  );

  void _fail(Object error) {
    _failure = error;
    if (_pending != null && !_pending!.isCompleted) {
      _pending!.completeError(error);
    }
  }

  void _notify() {
    if (_pending == null || _pending!.isCompleted) return;
    try {
      // Datecs SYN announces processing, not a new command or a retry request.
      // Consume it only at a frame boundary; the total exchange deadline remains.
      while (_buffer.isNotEmpty && _buffer.first == 0x16) {
        _buffer.removeAt(0);
      }
      final length = _length!(_buffer);
      if (length != null && _buffer.length >= length) {
        final result = _buffer.sublist(0, length);
        _buffer.removeRange(0, length);
        _pending!.complete(result);
      }
    } catch (error) {
      _fail(error);
    }
  }

  @override
  Future<void> writePrefix(List<int> bytes) async {
    if (_pending != null || _failure != null || _buffer.isNotEmpty) {
      throw StateError('Hardware connection unavailable for streaming.');
    }
    _socket.add(bytes);
    await _socket.flush().timeout(_replyTimeout);
  }

  @override
  Future<List<int>> exchange(
    List<int> request,
    int? Function(List<int>) frameLength,
  ) => _exchange(request, frameLength, false);

  @override
  Future<List<int>> exchangeReport(
    List<int> request,
    int? Function(List<int>) frameLength,
  ) => _exchange(request, frameLength, true);

  Future<List<int>> _exchange(
    List<int> request,
    int? Function(List<int>) frameLength,
    bool report,
  ) async {
    if (_pending != null) {
      throw StateError('Hardware command already in flight');
    }
    if (_failure != null) throw StateError('Hardware connection is closed');
    if (_buffer.isNotEmpty) {
      throw const FormatException('Unexpected unsolicited hardware data');
    }
    _length = frameLength;
    _pending = Completer<List<int>>();
    Timer? idleTimer;
    if (report) {
      _reportProgress = () {
        idleTimer?.cancel();
        idleTimer = Timer(
          ReportByteSession.idle,
          () => _fail(TimeoutException('Report idle deadline')),
        );
      };
      _reportProgress!();
    }
    try {
      _socket.add(request);
      // Waiting for the response also handles write errors, avoiding unobserved
      // response-future errors when a connection is lost during dispatch.
      return await _pending!.future.timeout(
        report ? ReportByteSession.total : _replyTimeout,
      );
    } catch (error) {
      _failure = error;
      _socket.destroy();
      rethrow;
    } finally {
      idleTimer?.cancel();
      _reportProgress = null;
      _pending = null;
      _length = null;
    }
  }

  @override
  Future<void> close() async {
    _socket.destroy();
    await _subscription.cancel();
  }
}
