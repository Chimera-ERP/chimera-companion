import 'dart:async';

import 'connection.dart';
import 'contracts.dart';
import 'fiscal_byte_session.dart';
import 'tcp_transport.dart';
import 'tremol_adapter.dart';

/// One Companion owns the serial port. Only the transport survives a checkout
/// step. Each step still constructs a driver with current settings and reads
/// the register again, including after a manual card confirmation.
class Fp21BluetoothLink {
  Fp21BluetoothLink({this.idleTimeout = const Duration(seconds: 20)});

  final Duration idleTimeout;
  Timer? _timer;
  FiscalByteSession? _port;
  String? _key;
  bool _inUse = false;
  int _generation = 0;

  Future<T> run<T>(
    FiscalConnection connection,
    Future<T> Function(TremolAdapter) operation, {
    Future<void> Function(Map<String, dynamic>)? checkpoint,
  }) async {
    if (_inUse) throw StateError('Portul fiscal este ocupat.');
    final target = connection.target;
    if (connection.model != FiscalModel.tremolFp21 ||
        target is! FiscalSerialEndpoint ||
        target.transport != 'bluetooth') {
      await release();
      return operation(TremolAdapter(connection, checkpoint: checkpoint));
    }

    _timer?.cancel();
    _inUse = true;
    final generation = _generation;
    var keep = false;
    try {
      if (_key != null && _key != target.key) await _closePort();
      final port = _port ??=
          await FiscalByteSession.connect(target) as FiscalByteSession;
      _key = target.key;
      final driver = TremolAdapter(
        connection,
        sessions: (_) async => _BorrowedPort(port),
        checkpoint: checkpoint,
      );
      final result = await operation(driver);
      keep =
          port.canReuse &&
          (result is! DeviceStatus || result.ready) &&
          (result is! HardwareResult ||
              result.outcome == CommandOutcome.succeeded);
      return result;
    } finally {
      _inUse = false;
      if (!keep || generation != _generation) {
        await release();
      } else {
        _timer = Timer(idleTimeout, () => unawaited(release()));
      }
    }
  }

  Future<void> release() async {
    _timer?.cancel();
    _generation++;
    // A settings change or shutdown must not interrupt an in-flight receipt.
    if (_inUse) return;
    await _closePort();
  }

  Future<void> _closePort() async {
    final port = _port;
    _port = null;
    _key = null;
    await port?.close();
  }
}

/// The driver closes its own view. The link closes the physical handle on a
/// failed exchange, expiry, equipment change, or shutdown. Nothing is replayed.
class _BorrowedPort implements ByteSession {
  _BorrowedPort(this._port);
  final FiscalByteSession _port;
  bool _closed = false;

  @override
  Future<List<int>> exchange(
    List<int> request,
    int? Function(List<int>) length,
  ) {
    if (_closed) throw StateError('Sesiunea fiscală s-a închis.');
    return _port.exchange(request, length);
  }

  @override
  Future<void> close() async => _closed = true;
}
