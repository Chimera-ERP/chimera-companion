import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

const _timeout = Duration(seconds: 8);
const _layoutName = 'Chimera Player.lfd';
const _assets = 'assets/signage/';

class S4PublicationException implements Exception {
  const S4PublicationException(this.code);
  final String code;
  bool get uncertain => code == 'publication-unknown';
  @override
  String toString() => code;
}

String _mac(String value) => value.replaceAll(RegExp('[:-]'), '').toLowerCase();

InternetAddress _target(String host, String mac, int mdcId) {
  final address = InternetAddress.tryParse(host);
  if (mdcId < 0 ||
      mdcId > 224 ||
      address == null ||
      address.type != InternetAddressType.IPv4 ||
      !RegExp(r'^[0-9a-f]{12}$').hasMatch(_mac(mac))) {
    throw const S4PublicationException('invalid-configuration');
  }
  final octets = address.rawAddress;
  if (!(octets[0] == 10 ||
      octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31 ||
      octets[0] == 192 && octets[1] == 168)) {
    throw const S4PublicationException('invalid-configuration');
  }
  return address;
}

// A single iterator retains bytes that arrive in the same TCP segment as the
// previous acknowledgement. Each exact read has a total deadline.
class _Channel {
  _Channel(this.socket) : input = StreamIterator(socket);
  final Socket socket;
  final StreamIterator<Uint8List> input;
  Uint8List remaining = Uint8List(0);

  Future<Uint8List> _read(int size) async {
    final result = Uint8List(size);
    var offset = 0;
    while (offset < size) {
      if (remaining.isEmpty) {
        if (!await input.moveNext()) throw const SocketException('EOF');
        remaining = input.current;
      }
      final count = size - offset < remaining.length
          ? size - offset
          : remaining.length;
      result.setRange(offset, offset + count, remaining);
      remaining = Uint8List.sublistView(remaining, count);
      offset += count;
    }
    return result;
  }

  Future<Uint8List> read(int size) => _read(size).timeout(_timeout);

  Future<void> write(List<int> bytes) async {
    socket.add(bytes);
    await socket.flush().timeout(_timeout);
  }

  Future<void> request(int command, [List<Object> fields = const []]) async {
    final body = utf8.encode(fields.join('>>>>'));
    final header = ByteData(10)
      ..setUint8(0, 0xad)
      ..setUint16(1, command)
      ..setUint16(3, 0xaf)
      ..setUint32(5, body.length);
    await write([...header.buffer.asUint8List(), ...body]);
  }

  Future<String> ack(int command, {bool login = false}) async {
    final header = ByteData.sublistView(await read(12));
    final size = header.getUint32(6);
    if (header.getUint16(2, Endian.little) != command || size > 65536) {
      throw const S4PublicationException('display-unreachable');
    }
    final acknowledgement = header.getUint8(10);
    if (acknowledgement != 0x41) {
      if (login && acknowledgement == 0x4e) {
        throw const S4PublicationException('authentication-failed');
      }
      throw const S4PublicationException('display-unreachable');
    }
    return utf8.decode(await read(size)).replaceFirst(RegExp(r'\x00+$'), '');
  }

  Future<void> endSession() async {
    try {
      await request(0x1008);
    } on Exception {
      // The socket closes regardless. Keep the actual operation's result.
    }
  }
}

Future<T> _connect<T>(
  InternetAddress address,
  int port,
  bool tls,
  Future<T> Function(_Channel) action,
) async {
  final Socket socket = tls
      ? await SecureSocket.connect(address, port, timeout: _timeout)
      : await Socket.connect(address, port, timeout: _timeout);
  final channel = _Channel(socket);
  try {
    return await action(channel);
  } finally {
    socket.destroy();
    await channel.input.cancel();
  }
}

int _sum(Iterable<int> bytes) => bytes.fold<int>(0, (sum, b) => sum + b) & 255;

// Only the two commissioned MDC identity reads are exposed by this adapter.
Future<Uint8List> _identityField(
  InternetAddress address,
  int mdcId,
  int command,
  List<int> args,
) => _connect(address, 1515, false, (channel) async {
  final request = [command, mdcId, args.length, ...args];
  await channel.write([0xaa, ...request, _sum(request)]);
  final header = await channel.read(4);
  if (header[0] != 0xaa ||
      header[1] != 0xff ||
      header[2] != mdcId ||
      header[3] < 2) {
    throw const S4PublicationException('display-identity-mismatch');
  }
  final reply = await channel.read(header[3] + 1);
  if (reply[0] != 0x41 ||
      reply[1] != command ||
      reply.last !=
          _sum([...header.skip(1), ...reply.take(reply.length - 1)])) {
    throw const S4PublicationException('display-identity-mismatch');
  }
  return Uint8List.sublistView(reply, 2, reply.length - 1);
});

Future<String> _displayName(
  InternetAddress address,
  String mac,
  int mdcId,
) async {
  final wired = await _identityField(address, mdcId, 0x1b, [0x81]);
  if (wired.length != 13 ||
      wired.first != 0x81 ||
      String.fromCharCodes(wired.skip(1)).toLowerCase() != _mac(mac)) {
    throw const S4PublicationException('display-identity-mismatch');
  }
  final name = utf8
      .decode(await _identityField(address, mdcId, 0x67, []))
      .replaceFirst(RegExp(r'\x00+$'), '');
  if (name.trim().isEmpty || name.contains(RegExp(r'[\x00-\x1f]'))) {
    throw const S4PublicationException('display-identity-mismatch');
  }
  return name;
}

Future<String> _availability(InternetAddress address, bool tls) =>
    _connect(address, tls ? 58443 : 58585, tls, (channel) async {
      await channel.request(0x1005);
      final value = await channel.ack(0x0510);
      await channel.endSession();
      return switch (value) {
        'FALSE' => 'ready',
        'TRUE' => 'busy',
        'BLOCKED' => 'blocked',
        _ => 'unreachable',
      };
    });

Future<String> checkS4Player({
  required String host,
  required String expectedWiredMac,
  int mdcId = 0,
  required bool tls,
}) async {
  try {
    final address = _target(host, expectedWiredMac, mdcId);
    await _displayName(address, expectedWiredMac, mdcId);
    return await _availability(address, tls);
  } on S4PublicationException catch (error) {
    return error.code == 'display-identity-mismatch'
        ? 'identity-mismatch'
        : 'unreachable';
  } on Exception {
    return 'unreachable';
  }
}

typedef _Item = ({String path, String name, int kind, List<int> bytes});

enum S4LayoutOrientation { landscape, portrait }

Future<List<_Item>> _project(Uri url, S4LayoutOrientation orientation) async {
  if (url.scheme != 'https' ||
      url.port < 1 ||
      url.port > 65535 ||
      url.host.length > 253 ||
      !RegExp(
        r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$',
      ).hasMatch(url.host) ||
      url.authority.contains('@') ||
      url.hasFragment ||
      url.hasQuery) {
    throw const S4PublicationException('invalid-configuration');
  }
  final portrait = orientation == S4LayoutOrientation.portrait;
  final layoutTemplate = await rootBundle.loadString('${_assets}player.lfd');
  final scheduleTemplate = await rootBundle.loadString('${_assets}player.sch');
  // Give a revised persistent project fresh IDs even when its URL is unchanged.
  final version = sha256.convert(
    utf8.encode(
      jsonEncode([layoutTemplate, scheduleTemplate, orientation.name]),
    ),
  );
  String id(String kind) {
    final hex = sha256.convert(utf8.encode('$version\n$kind\n$url')).toString();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-8${hex.substring(13, 16)}-8${hex.substring(17, 20)}-${hex.substring(20, 32)}';
  }

  final layoutId = id('layout').toUpperCase();
  // Preserve the Express S4 schedule group that appears in the player list.
  final programId = '0000361d${id('schedule').substring(8)}';
  final layout = utf8.encode(
    layoutTemplate
        .replaceAll('{{LAYOUT_ID}}', layoutId)
        .replaceAll('{{WIDTH}}', portrait ? '1080' : '1920')
        .replaceAll('{{HEIGHT}}', portrait ? '1920' : '1080')
        .replaceAll('{{FILE_ID}}', id('file').toUpperCase())
        .replaceAll(
          '{{PLAYER_URL}}',
          url.toString().replaceAll(']]>', ']]]]><![CDATA[>'),
        ),
  );
  final schedule = utf8.encode(
    scheduleTemplate
        .replaceAll('{{LAYOUT_ID}}', layoutId)
        .replaceAll('{{PROGRAM_ID}}', programId)
        .replaceAll('{{LAYOUT_SIZE}}', layout.length.toString()),
  );
  Future<Uint8List> preview(String ext) async =>
      Uint8List.sublistView(await rootBundle.load('${_assets}player.$ext.png'));
  final schedules = 'Schedules/$programId', contents = 'Contents/$layoutId';
  return [
    (
      path: schedules,
      name: 'localsch.sch.png',
      kind: 1,
      bytes: await preview('sch'),
    ),
    (path: schedules, name: 'localsch.sch', kind: 4, bytes: schedule),
    (
      path: contents,
      name: '$_layoutName.png',
      kind: 1,
      bytes: await preview('lfd'),
    ),
    (path: contents, name: _layoutName, kind: 5, bytes: layout),
  ];
}

/// Completes after all four files have been acknowledged. The caller must
/// durably reserve the operation in beforeTransfer before returning from it.
Future<void> publishS4Player({
  required String host,
  required String expectedWiredMac,
  int mdcId = 0,
  required bool tls,
  S4LayoutOrientation layoutOrientation = S4LayoutOrientation.landscape,
  required String operatorPin,
  required Uri playerUrl,
  required Future<void> Function() beforeTransfer,
}) async {
  final address = _target(host, expectedWiredMac, mdcId);
  if (!RegExp(r'^[0-9]{4,8}$').hasMatch(operatorPin)) {
    throw const S4PublicationException('invalid-pin');
  }
  final items = await _project(playerUrl, layoutOrientation);
  var reserving = false;
  var transferStarted = false;
  try {
    final name = await _displayName(address, expectedWiredMac, mdcId);
    final state = await _availability(address, tls);
    if (state != 'ready') throw S4PublicationException('display-$state');
    await _connect(address, tls ? 48443 : 48484, tls, (channel) async {
      await channel.request(0x1004, [operatorPin]);
      final identity = (await channel.ack(0x0410, login: true)).split('>>>>');
      try {
        if (identity.first != name ||
            identity.length > 6 &&
                identity[6].trim().isNotEmpty &&
                _mac(identity[6].trim()) != _mac(expectedWiredMac)) {
          throw const S4PublicationException('display-identity-mismatch');
        }
        reserving = true;
        await beforeTransfer();
        reserving = false;
        transferStarted = true;
        final size = items.fold<int>(
          0,
          (value, item) => value + item.bytes.length,
        );
        await channel.request(0x2004, [items.length, size, 0]);
        await channel.ack(0x0420);
        final stamp = DateTime.now().millisecondsSinceEpoch;
        for (final item in items) {
          await channel.request(0x2001, [
            item.bytes.length,
            item.kind,
            item.path,
            item.name,
            stamp,
          ]);
          await channel.ack(0x0120);
          await channel.write(item.bytes);
          await channel.ack(0x0320);
        }
      } finally {
        await channel.endSession();
      }
    });
  } on Exception catch (error) {
    if (reserving) rethrow;
    if (transferStarted) {
      throw const S4PublicationException('publication-unknown');
    }
    if (error is S4PublicationException) rethrow;
    throw const S4PublicationException('display-unreachable');
  }
}
