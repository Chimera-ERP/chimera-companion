import 'dart:convert';
import 'dart:typed_data';

import 'package:chimera_companion/hardware/connection.dart';
import 'package:chimera_companion/hardware/tcp_transport.dart';
import 'package:chimera_companion/hardware/tremol_adapter.dart';
import 'package:chimera_companion/hardware/tremol_protocol.dart';
import 'package:chimera_companion/hardware/tremol_settings.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'adapters_test.dart' as fixture;

class SettingsPeer extends fixture.TremolPeer implements FiscalStreamSession {
  final stream = <int>[];
  final chunks = <int>[];
  final networkRequests = <String>[];
  String modules = 'R;D;D;1;1;0;1';
  String counters = '5;42;57;1;25-10-2026 02:58';
  String? footerReply;
  final footerWrites = <String>[];
  bool loseLogo = false, refuseLogo = false, loseSave = false;
  int finalSegments = 0;
  @override
  Future<void> writePrefix(List<int> bytes) async {
    stream.addAll(bytes);
    chunks.add(bytes.length);
  }

  @override
  Future<List<int>> exchange(
    List<int> request,
    int? Function(List<int>) length,
  ) async {
    if (request.length > 3 && request[3] == 0x69 && footerReply != null) {
      commands.add(0x69);
      expect(ascii.decode(request.sublist(4, request.length - 3)), 'F;1');
      return TremolProtocol.encode(
        request[2],
        0x69,
        ascii.encode(footerReply!),
      );
    }
    if (request.length > 3 && request[3] == 0x49) {
      footerWrites.add(ascii.decode(request.sublist(4, request.length - 3)));
    }
    if (request.length > 3 && request[3] == 0x68) {
      commands.add(0x68);
      return TremolProtocol.encode(
        request[2],
        0x68,
        ascii.encode('25-10-2026 03:00'),
      );
    }
    if (request.length > 3 && request[3] == 0x6e) {
      expect(ascii.decode(request.sublist(4, request.length - 3)), '5');
      commands.add(0x6e);
      return TremolProtocol.encode(request[2], 0x6e, ascii.encode(counters));
    }
    if (stream.isNotEmpty) {
      finalSegments++;
      stream.addAll(request);
      chunks.add(request.length);
      if (loseLogo) throw StateError('lost ACK');
      final seq = stream[2], flags = refuseLogo ? 0x34 : 0x30;
      final sum = seq ^ 0x30 ^ flags;
      return [6, seq, 0x30, flags, 0x30 + (sum >> 4), 0x30 + (sum & 15), 10];
    }
    if (request.length > 3 && request[3] == 0x4e) {
      final payload = ascii.decode(request.sublist(4, request.length - 3));
      networkRequests.add(payload);
      if (payload == 'R;D;D') {
        return TremolProtocol.encode(request[2], 0x4e, ascii.encode(modules));
      }
      if (payload == 'P;A' && loseSave) throw StateError('lost save ACK');
    }
    return super.exchange(request, length);
  }
}

Uint8List logoFixture(int width) {
  final size = 62 + width * 10;
  final bmp = Uint8List(size);
  final h = ByteData.sublistView(bmp);
  void word(int pos, int value) => h.setUint16(pos, value, Endian.little);
  void dword(int pos, int value) => h.setUint32(pos, value, Endian.little);
  word(0, 0x4d42);
  dword(2, size);
  dword(10, 62);
  dword(14, 40);
  dword(18, width);
  dword(22, 80);
  word(26, 1);
  word(28, 1);
  dword(34, size - 62);
  dword(46, 2);
  dword(50, 2);
  dword(58, 0xffffff);
  for (var i = 62; i < size; i++) {
    bmp[i] = i.isEven ? 0x96 : 0x2d;
  }
  return bmp;
}

void main() {
  final config = TremolSettings(FiscalModel.tremolFp21);
  late SettingsPeer peer;
  late TremolAdapter adapter;
  setUp(() {
    peer = SettingsPeer();
    adapter = TremolAdapter(
      fixture.connection(model: FiscalModel.tremolFp21),
      sessions: (_) async => peer,
    );
  });
  test(
    'Tremol catalog is named, model-specific and excludes stored password queries',
    () {
      expect(TremolSettings(FiscalModel.datecsDp25).catalog, isEmpty);
      final ids = config.catalog.map((e) => e['id']).toList();
      expect(ids.toSet().length, ids.length);
      for (final id in [
        'tcpPassword',
        'bluetoothPassword',
        'gprsPassword',
        'wifiPassword',
        'serverPassword',
      ]) {
        expect(
          config.catalog.singleWhere((s) => s['id'] == id)['canRead'],
          false,
        );
        expect(() => config.readPacket(id, {}), throwsFormatException);
      }
      expect(() => config.writePacket('raw', {}, {}), throwsFormatException);
      expect(
        () =>
            config.writePacket('activeLogo', {}, {'slot': 1, 'command': 0x3f}),
        throwsFormatException,
      );
      expect(
        () => TremolSettings(
          FiscalModel.tremolM20,
        ).writePacket('activeLogo', {}, {'slot': 2}),
        throwsFormatException,
      );
      expect(config.writePacket('activeLogo', {}, {'slot': 9}).data, [57]);
    },
  );
  test(
    'operator read returns only the selected name and ignores all password bytes',
    () async {
      final result = await adapter.readSettings('operator', {'number': 1});
      expect(result, {'name': 'Test operator'});
      expect(jsonEncode(result), isNot(contains('1234')));
      final raw = [...ascii.encode('3;Peer;'), 0x00, 0x01, 0x02, 0xff];
      expect(config.decode('operator', {'number': 3}, raw), {'name': 'Peer'});
      expect(
        () => config.decode('operator', {'number': 2}, raw),
        throwsFormatException,
      );
      expect(
        () => config.writePacket('operator', {'number': 3}, {'name': 'Peer'}),
        throwsFormatException,
      );
    },
  );
  test('programming frames require complete values and reject delimiters', () {
    final fields = {
      'A': '21',
      'B': '11.0',
      'C': '0',
      'D': '99.99',
      'password': 'abcdef',
    };
    final packet = config.writePacket('vatRates', {}, fields);
    expect(packet.command, 0x42);
    expect(ascii.decode(packet.data), 'abcdef;21.00;11.00;00.00;99.99;00.00');
    expect(
      () => config.writePacket('vatRates', {}, {...fields, 'C': '1.234'}),
      throwsFormatException,
    );
    expect(
      () => config.writePacket('header', {'line': 9}, {'text': 'test'}),
      throwsFormatException,
    );
    expect(
      () => config.writePacket('greeting', {}, {'text': 'x;y'}),
      throwsFormatException,
    );
    expect(
      () => config.writePacket('printerParameters', {}, {'printLogo': true}),
      throwsFormatException,
    );
    expect(
      config.decode('header', {'line': 2}, ascii.encode('H;2;Hello   ;')),
      {'text': 'Hello'},
    );
    expect(
      () => config.decode('header', {'line': 1}, ascii.encode('H;2;Hello')),
      throwsFormatException,
    );
  });
  test(
    'preflight rejects open documents, non-zero Z and refused setting writes',
    () async {
      peer.statusBytes[2] = 2;
      await expectLater(
        adapter.writeSettings('activeLogo', {}, {'slot': 1}),
        throwsFormatException,
      );
      expect(peer.commands, [0x20]);
      peer.commands.clear();
      peer.statusBytes[2] = 0;
      peer.statusBytes[1] = 8;
      await expectLater(
        adapter.writeSettings('clock', {}, {'dateTime': '2026-12-10T12:15'}),
        throwsFormatException,
      );
      expect(peer.commands, [0x20]);
      peer.statusBytes[1] = 0;
      peer.reject03On = 0x23;
      await expectLater(
        adapter.writeSettings('activeLogo', {}, {'slot': 1}),
        throwsFormatException,
      );
      peer.reject03On = null;
      peer.loseOn = 0x23;
      await expectLater(
        adapter.writeSettings('activeLogo', {}, {'slot': 1}),
        throwsA(isA<TremolSettingWriteUnknown>()),
      );
    },
  );
  for (final columns in [32, 42, 48, 64]) {
    test(
      'FP21 footer keeps leading spaces and uses the returned width $columns',
      () async {
        peer.footerReply = 'F;1;${' ' * columns};';
        expect(await adapter.readSettings('footer', {'line': 1}), {
          'text': '',
          'lineWidth': columns,
        });
        final label = '${' ' * ((columns - 4) ~/ 2)}SHOP';
        await adapter.writeSettings('footer', {'line': 1}, {'text': label});
        expect(peer.footerWrites, ['F;1;${label.padRight(columns)}']);
        expect(peer.commands, [0x69, 0x20, 0x69, 0x49]);
      },
    );
  }
  test('a short unpadded response does not shrink the next footer', () async {
    peer.footerReply = 'F;1;Old;';
    expect(await adapter.readSettings('footer', {'line': 1}), {'text': 'Old'});
    await adapter.writeSettings('footer', {'line': 1}, {'text': 'New message'});
    expect(peer.footerWrites, ['F;1;${'New message'.padRight(48)}']);
  });
  test(
    'FP21 never truncates the footer or writes to a mismatched line',
    () async {
      for (final reply in [
        'F;1;${' ' * 32}',
        'F;2;${' ' * 48}',
        'F;1;${' ' * 65}',
      ]) {
        peer.footerReply = reply;
        await expectLater(
          adapter.writeSettings('footer', {'line': 1}, {'text': 'A' * 33}),
          throwsFormatException,
        );
      }
      expect(peer.footerWrites, isEmpty);
    },
  );
  test(
    'FP21 footer refusal retains the verified device code without the text',
    () async {
      peer.footerReply = 'F;1;${' ' * 48}';
      peer.reject03On = 0x49;
      await expectLater(
        adapter.writeSettings('footer', {'line': 1}, {'text': 'SHOP'}),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'reason',
            allOf(contains('(03)'), isNot(contains('SHOP'))),
          ),
        ),
      );
      expect(peer.footerWrites, hasLength(1));
    },
  );
  test('FP21 never retries a footer after loss of acknowledgement', () async {
    peer.footerReply = 'F;1;${' ' * 48}';
    peer.loseOn = 0x49;
    await expectLater(
      adapter.writeSettings('footer', {'line': 1}, {'text': 'SHOP'}),
      throwsA(isA<TremolSettingWriteUnknown>()),
    );
    expect(peer.footerWrites, hasLength(1));
  });
  test(
    'reading the clock does not need a write or the daily counters',
    () async {
      peer.counters = '5;42;57;1;not-a-date';
      expect(await adapter.readSettings('clock', {}), {
        'dateTime': '2026-10-25T03:00:00',
      });
      expect(peer.commands, [0x68]);
    },
  );
  test(
    'FP21 accepts five-column space-padded counters only after the last FM minute',
    () async {
      peer.counters = '5;    4;    7;    1;25-10-2026 02:58;';
      await expectLater(
        adapter.writeSettings('clock', {}, {'dateTime': '2026-10-25T02:58:59'}),
        throwsFormatException,
      );
      expect(peer.commands, [0x20, 0x6e]);
      peer.commands.clear();
      await adapter.writeSettings('clock', {}, {
        'dateTime': '2026-10-25T02:59:00',
      });
      expect(peer.commands, [0x20, 0x6e, 0x48]);
      expect(
        ascii.decode(
          peer.requests.last.sublist(4, peer.requests.last.length - 3),
        ),
        '25-10-26 02:59:00',
      );
      peer.commands.clear();
      peer.counters = '5;   42;  138;    2;25-10-2026 02:58;';
      await adapter.writeSettings('clock', {}, {
        'dateTime': '2026-10-25T03:01',
      });
      expect(peer.commands, [0x20, 0x6e, 0x48]);
    },
  );
  test(
    'invalid counter layouts or dates cannot reach clock programming',
    () async {
      for (final fields in [
        '    4;    0;    1',
        '     ;    7;    1',
        '  4 2;    7;    1',
        '4    ;    7;    1',
        '    4;   +7;    1',
        '    4;    7;     1',
        '    4;    7; 1',
        '    4;    7;\t   1',
        '    4;    7;    1;0',
      ]) {
        peer.counters = '5;$fields;25-10-2026 02:58;';
        await expectLater(
          adapter.writeSettings('clock', {}, {'dateTime': '2026-10-25T03:01'}),
          throwsFormatException,
        );
        expect(peer.commands, [0x20, 0x6e]);
        peer.commands.clear();
      }
      peer.counters = '5;    4;    7;    1;31-02-2026 02:58;';
      await expectLater(
        adapter.writeSettings('clock', {}, {'dateTime': '2026-10-25T03:01'}),
        throwsFormatException,
      );
      expect(peer.commands, [0x20, 0x6e]);
    },
  );
  test('FP21 counter padding does not change the M20 clock guard', () async {
    final other = TremolAdapter(
      fixture.connection(model: FiscalModel.tremolM20),
      sessions: (_) async => peer,
    );
    peer.counters = '5;    4;    7;    1;25-10-2026 02:58;';
    await expectLater(
      other.writeSettings('clock', {}, {'dateTime': '2026-10-25T03:01'}),
      throwsFormatException,
    );
    expect(peer.commands, [0x20, 0x6e]);
  });
  test(
    'clock refusal keeps its ACK code while a lost response stays unknown',
    () async {
      peer.reject03On = 0x48;
      await expectLater(
        adapter.writeSettings('clock', {}, {'dateTime': '2026-10-25T03:01'}),
        throwsA(
          isA<TremolClockRejection>().having(
            (error) => error.message,
            'verified ACK',
            contains('(03)'),
          ),
        ),
      );
      expect(peer.commands, [0x20, 0x6e, 0x48]);
      peer.commands.clear();
      peer.reject03On = null;
      peer.loseOn = 0x48;
      await expectLater(
        adapter.writeSettings('clock', {}, {'dateTime': '2026-10-25T03:02'}),
        throwsA(isA<TremolSettingWriteUnknown>()),
      );
      expect(peer.commands, [0x20, 0x6e, 0x48]);
    },
  );
  test(
    'clock guards the latest FM entry after Z and allows a later same-day DST correction',
    () async {
      // Z 42 was followed by a fiscal programming entry (FM block 57).
      await expectLater(
        adapter.writeSettings('clock', {}, {'dateTime': '2026-10-25T02:57:59'}),
        throwsFormatException,
      );
      expect(peer.commands, [0x20, 0x6e]);
      peer.commands.clear();
      await adapter.writeSettings('clock', {}, {
        'dateTime': '2026-10-25T03:01',
      });
      expect(peer.commands, [0x20, 0x6e, 0x48]);
      final packet = peer.requests.last;
      expect(
        ascii.decode(packet.sublist(4, packet.length - 3)),
        '25-10-26 03:01:00',
      );
      for (final counters in [
        '5;42;x;1;25-10-2026 02:58',
        '5;42;0;1;00-00-0000 00:00',
        '5;42;57;1;31-02-2026 12:00',
      ]) {
        expect(
          () => validateTremolClockChange(
            '2026-10-25T03:01',
            ascii.encode(counters),
          ),
          throwsFormatException,
        );
      }
    },
  );
  test(
    'network writes gate installed modules and save once after staging',
    () async {
      peer.modules = 'R;D;D;1;0;0;1';
      await expectLater(
        adapter.writeSettings('wifiPassword', {}, {'value': 'test-only'}),
        throwsFormatException,
      );
      expect(peer.networkRequests, ['R;D;D']);
      peer.modules = 'R;D;D;1;1;0;1';
      peer.networkRequests.clear();
      peer.loseSave = true;
      await expectLater(
        adapter.writeSettings('wifiPassword', {}, {'value': 'test-only'}),
        throwsA(isA<TremolSettingWriteUnknown>()),
      );
      expect(peer.networkRequests, ['R;D;D', 'P;W;P;9;test-only', 'P;A']);
    },
  );
  test(
    'logo wire stream matches the original vendor utility PTY capture',
    () async {
      final bytes = logoFixture(576);
      expect(
        sha256.convert(bytes).toString(),
        'ed39a0a5309012fe3d636478bd157b109d4916e40f4ee743419c3447d394a625',
      );
      await adapter.writeSettings(
        'logo',
        {'slot': 3},
        {'bitmap': base64.encode(bytes)},
      );
      expect(peer.chunks, [5, 16, ...List.filled(58, 100), 6]);
      expect(peer.finalSegments, 1);
      final statusSequence = peer.requests.firstWhere((r) => r.first == 2)[2];
      expect(
        peer.stream[2],
        statusSequence == 0x9f ? 0x20 : statusSequence + 1,
      );
      // The reference PTY capture used sequence 21h; all other bytes must match.
      final capturedSequenceStream = List<int>.from(peer.stream)..[2] = 0x21;
      expect(
        sha256.convert(capturedSequenceStream).toString(),
        '0169f74645ad62360e45274ae2626c6c00d338bb1fed1b94bd88a4651af7b258',
      );
    },
  );
  test(
    'logo rejects wrong geometry and malformed offsets before opening the register',
    () {
      final bmp = logoFixture(576)..[10] = 0;
      for (final bytes in [bmp, logoFixture(384)]) {
        expect(
          () => config.writePacket(
            'logo',
            {'slot': 3},
            {'bitmap': base64.encode(bytes)},
          ),
          throwsFormatException,
        );
      }
    },
  );
  for (final lose in [true, false]) {
    test(
      'logo ${lose ? 'lost ACK is unknown' : 'explicit refusal is rejected'} and never repeats',
      () async {
        peer.loseLogo = lose;
        peer.refuseLogo = !lose;
        await expectLater(
          adapter.writeSettings(
            'logo',
            {'slot': 3},
            {'bitmap': base64.encode(logoFixture(576))},
          ),
          lose
              ? throwsA(isA<TremolSettingWriteUnknown>())
              : throwsFormatException,
        );
        expect(peer.finalSegments, 1);
      },
    );
  }
}
