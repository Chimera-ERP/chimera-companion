import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chimera_companion/signage/s4_publication.dart';
import 'package:flutter_test/flutter_test.dart';

const _host = '192.168.241.9';
const _mac = '02:aa:bb:cc:dd:ee';
final _url = Uri.parse('https://venue.example/player/');

List<int> _mdc(int id, int command, List<int> data) {
  final body = [0xff, id, data.length + 2, 0x41, command, ...data];
  return [0xaa, ...body, body.reduce((a, b) => a + b) & 255];
}

List<int> _ack(int command, [String text = '']) {
  final payload = utf8.encode(text);
  final header = ByteData(12)
    ..setUint16(2, command, Endian.little)
    ..setUint32(6, payload.length)
    ..setUint8(10, 0x41);
  return [...header.buffer.asUint8List(), ...payload];
}

class _Panel {
  _Panel({
    this.replyId = 0,
    this.mac = '02aabbccddee',
    this.name = 'Unit A',
    this.state = 'FALSE',
    this.declineStart = false,
    this.rejectLogin = false,
    this.unexpectedLoginCommand = false,
  });
  final int replyId;
  final String mac, name, state;
  final bool declineStart, rejectLogin, unexpectedLoginCommand;
  final ports = <int>[];
  final received = <Future<List<int>>>[];

  Future<T> run<T>(Future<T> Function() action) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    var clientIndex = 0;
    final zone = Zone.current;
    server.listen((socket) {
      final index = clientIndex++;
      final response = switch (index) {
        0 => _mdc(replyId, 0x1b, [0x81, ...ascii.encode(mac)]),
        1 => _mdc(replyId, 0x67, utf8.encode('Unit A')),
        2 => _ack(0x0510, state),
        _ => [
          ...(_ack(unexpectedLoginCommand ? 0xffff : 0x0410, name)
            ..[10] = rejectLogin ? 0x4e : 0x41),
          if (declineStart)
            ..._ack(0xffff)
          else if (name == 'Unit A') ...[
            ..._ack(0x0420),
            for (var i = 0; i < 4; i++) ...[..._ack(0x0120), ..._ack(0x0320)],
          ],
        ],
      };
      socket.add(response);
      received.add(
        socket
            .fold<List<int>>([], (bytes, chunk) => bytes..addAll(chunk))
            .whenComplete(socket.destroy),
      );
    });
    try {
      return await IOOverrides.runZoned(
        action,
        socketConnect: (host, port, {sourceAddress, sourcePort = 0, timeout}) {
          expect((host as InternetAddress).address, _host);
          ports.add(port);
          return zone.run(
            () => Socket.connect(InternetAddress.loopbackIPv4, server.port),
          );
        },
      );
    } finally {
      await server.close();
      await Future.wait(received);
    }
  }

  Future<void> publish(
    Future<void> Function() reserve, {
    Uri? playerUrl,
    S4LayoutOrientation orientation = S4LayoutOrientation.landscape,
  }) => run(
    () => publishS4Player(
      host: _host,
      expectedWiredMac: _mac,
      tls: false,
      operatorPin: '1234',
      playerUrl: playerUrl ?? _url,
      layoutOrientation: orientation,
      beforeTransfer: reserve,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'both identity reads use the commissioned unicast address and checksum',
    () async {
      final panel = _Panel(replyId: 224);
      final state = await panel.run(
        () => checkS4Player(
          host: _host,
          expectedWiredMac: _mac,
          tls: false,
          mdcId: 224,
        ),
      );
      expect(state, 'ready');
      expect(await panel.received[0], [
        0xaa,
        0x1b,
        224,
        1,
        0x81,
        (0x1b + 224 + 1 + 0x81) & 255,
      ]);
      expect(await panel.received[1], [0xaa, 0x67, 224, 0, (0x67 + 224) & 255]);
    },
  );
  test(
    'a valid acknowledgement from another unicast ID stops before readiness',
    () async {
      final panel = _Panel(replyId: 0);
      expect(
        await panel.run(
          () => checkS4Player(
            host: _host,
            expectedWiredMac: _mac,
            tls: false,
            mdcId: 1,
          ),
        ),
        'identity-mismatch',
      );
      expect(panel.ports, [1515]);
    },
  );
  test(
    'checks the wired identity before requesting readiness or authenticating',
    () async {
      final panel = _Panel(mac: '02aabbccddef');
      expect(
        await panel.run(
          () => checkS4Player(host: _host, expectedWiredMac: _mac, tls: false),
        ),
        'identity-mismatch',
      );
      expect(panel.ports, [1515]);
    },
  );
  test(
    'busy or blocked readiness does not open a publication connection',
    () async {
      for (final state in ['TRUE', 'BLOCKED']) {
        final panel = _Panel(state: state);
        expect(
          await panel.run(
            () =>
                checkS4Player(host: _host, expectedWiredMac: _mac, tls: false),
          ),
          state == 'TRUE' ? 'busy' : 'blocked',
        );
        expect(panel.ports, [1515, 1515, 58585]);
      }
    },
  );
  test('a rejected PIN cannot reserve or start a transfer', () async {
    final panel = _Panel(rejectLogin: true, name: '');
    await expectLater(
      panel.publish(() async => fail('reserved')),
      throwsA(
        isA<S4PublicationException>().having(
          (e) => e.code,
          'code',
          'authentication-failed',
        ),
      ),
    );
    expect((await panel.received.last).length, 14); // Only login and PIN.
  });
  test(
    'an unrelated acknowledgement cannot be reported as a rejected operator PIN',
    () async {
      final panel = _Panel(unexpectedLoginCommand: true, name: '');
      await expectLater(
        panel.publish(() async => fail('reserved')),
        throwsA(
          isA<S4PublicationException>().having(
            (e) => e.code,
            'code',
            'display-unreachable',
          ),
        ),
      );
      expect((await panel.received.last).length, 14);
    },
  );
  test(
    'conflicting wired MAC in authenticated reply refuses transfer',
    () async {
      final panel = _Panel(
        name: ['Unit A', '', '', '', '', '', '02:aa:bb:cc:dd:ef'].join('>>>>'),
      );
      await expectLater(
        panel.publish(() async => fail('reserved')),
        throwsA(
          isA<S4PublicationException>().having(
            (e) => e.code,
            'code',
            'display-identity-mismatch',
          ),
        ),
      );
      expect((await panel.received.last).length, 24);
    },
  );
  test(
    'authenticated name mismatch refuses the transfer before reservation',
    () async {
      final panel = _Panel(name: 'Unit B');
      await expectLater(
        panel.publish(() async => fail('reserved')),
        throwsA(
          isA<S4PublicationException>().having(
            (e) => e.code,
            'code',
            'display-identity-mismatch',
          ),
        ),
      );
      final data = latin1.decode(await panel.received.last);
      expect(data, isNot(contains('localsch')));
      expect(data.length, 24); // login + PIN, then end this session.
    },
  );
  test(
    'a reservation conflict closes the session without negotiating files',
    () async {
      final panel = _Panel(name: 'Unit A>>>>ignored');
      final conflict = Exception('already consumed');
      await expectLater(
        panel.publish(() async => throw conflict),
        throwsA(same(conflict)),
      );
      expect((await panel.received.last).length, 24);
    },
  );
  test('loss of transfer acknowledgement requires reconciliation', () async {
    final panel = _Panel(declineStart: true);
    var reservations = 0;
    await expectLater(
      panel.publish(() async {
        reservations++;
      }),
      throwsA(
        isA<S4PublicationException>().having(
          (e) => e.uncertain,
          'uncertain',
          true,
        ),
      ),
    );
    expect(reservations, 1);
    expect(panel.ports, [1515, 1515, 58585, 48484]);
  });
  test(
    'publishes the bundled fixed schedule and commissioned player only',
    () async {
      final panel = _Panel();
      var reservations = 0;
      await panel.publish(() async {
        reservations++;
      });
      expect(reservations, 1);
      final data = latin1.decode(await panel.received.last);
      expect(data, contains('localsch.sch.png'));
      expect(data, contains('Chimera Player.lfd.png'));
      expect(data, contains('<![CDATA[https://venue.example/player/]]>'));
      // A repeated publication recovers the same project. An older Companion
      // published the v1 project at this same URL with the IDs below.
      final retry = _Panel();
      await retry.publish(() async {});
      final retryData = latin1.decode(await retry.received.last);
      for (final tag in [
        RegExp(r'<program_id>(0000361d-[a-f0-9-]+)</program_id>'),
        RegExp(r'<Content datalinkTemplate="false" id="([A-F0-9-]+)"'),
        RegExp(r'<FileID>([A-F0-9-]+)</FileID>'),
      ]) {
        final id = tag.firstMatch(data)!.group(1);
        expect(tag.firstMatch(retryData)!.group(1), id);
      }
      for (final oldId in [
        '0000361d-f9e3-87c8-8d24-c7de3e16bde0',
        'C647D832-2C5B-898D-81AB-5C8954F7BFE2',
        '96988462-44EE-8623-89AA-B5CF3F31CE0C',
      ]) {
        expect(data, isNot(contains(oldId)));
      }
      final schedule = data.substring(
        data.indexOf('<program '),
        data.indexOf('</program>'),
      );
      expect(schedule, isNot(contains('{{')));
      final xmlStart = data.indexOf('<Content ');
      final xmlEnd = data.indexOf('</Content>', xmlStart) + '</Content>'.length;
      final layout = data.substring(xmlStart, xmlEnd);
      expect(layout, isNot(contains('{{')));
      final layoutSize = utf8.encode(layout).length;
      expect(data, contains('<size>$layoutSize</size>'));
    },
  );
  test(
    'landscape and portrait fill their LFD canvas and retain full schedule coverage',
    () async {
      final ids = <String>{};
      for (final orientation in S4LayoutOrientation.values) {
        final panel = _Panel();
        await panel.publish(() async {}, orientation: orientation);
        final data = latin1.decode(await panel.received.last);
        final portrait = orientation == S4LayoutOrientation.portrait;
        final layout = data.substring(
          data.indexOf('<Content '),
          data.indexOf('</Content>'),
        );
        for (final (name, type, value) in [
          ('WebRefresh', 'Number', '0'),
          ('WebRefreshNew', 'Time', '00:00:00'),
        ]) {
          final properties = RegExp(
            '<$name type="$type">\\s*<KeyFrame time="0">([^<]+)</KeyFrame>\\s*</$name>',
          ).allMatches(layout);
          expect(properties.map((entry) => entry.group(1)), [value]);
        }
        for (final name in [
          'DisplayWidth',
          'DisplayHeight',
          'Width',
          'Height',
        ]) {
          final size = name.endsWith('Width') == portrait ? 1080 : 1920;
          expect(
            data,
            matches(
              RegExp(
                '<$name type="[^"]+">\\s*<KeyFrame time="0">$size</KeyFrame>',
              ),
            ),
          );
        }
        expect(
          data,
          contains('<X>0</X><Y>0</Y><Width>100</Width><Height>100</Height>'),
        );
        expect(data, contains('<![CDATA[$_url]]>'));
        ids.add(
          RegExp(
            '<Content datalinkTemplate="false" id="([^"]+)"',
          ).firstMatch(data)!.group(1)!,
        );
      }
      expect(ids, hasLength(2));
    },
  );

  test('preserves the configured HTTPS path in the Web widget', () async {
    final url = Uri.parse(
      'https://cdn.venue.example:8443/deployments/copou/a&b/%5D%5D%3E/index.html',
    );
    final panel = _Panel();
    await panel.publish(() async {}, playerUrl: url);
    final data = latin1.decode(await panel.received.last);
    expect(data, contains('<![CDATA[$url]]>'));
  });
  test(
    'refuses insecure schemes, user information, query strings, fragments and non-DNS hosts',
    () async {
      for (final url in [
        'https://venue.example/other#',
        'https://venue.example/other?',
        'https://venue.example/other#fragment',
        'https://192.168.241.9/other',
        'https://venue.example/player/?x',
        'https://user@venue.example/player/',
        'http://venue.example/player/',
      ]) {
        await expectLater(
          publishS4Player(
            host: _host,
            expectedWiredMac: _mac,
            tls: false,
            operatorPin: '1234',
            playerUrl: Uri.parse(url),
            beforeTransfer: () async => fail('reserved'),
          ),
          throwsA(
            isA<S4PublicationException>().having(
              (e) => e.code,
              'code',
              'invalid-configuration',
            ),
          ),
        );
      }
    },
  );
}
