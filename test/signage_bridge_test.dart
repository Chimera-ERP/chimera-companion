import 'dart:io';
import 'package:chimera_companion/signage/s4_publication.dart';
import 'package:chimera_companion/signage/s4_receiver.dart';
import 'package:chimera_companion/signage/signage_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

const _api = '/api/signage/companion';
const _location = 'location-a';
const _installation = 'installation-a';
const _request = '00000000-0000-4000-8000-000000000001';
const _complete = '$_api/publications/$_request/complete';
const _retiredRequest = '00000000-0000-4000-8000-000000000002';
const _retiredComplete = '$_api/publications/$_retiredRequest/complete';
const _nativeId = 'display-a';
const _host = '192.168.241.9';
const _mac = '02:aa:bb:cc:dd:ee';
const _player = 'https://venue.example/player/';
const _display = {
  'nativeId': _nativeId,
  'displayIp': _host,
  'displayMac': _mac,
  'tls': true,
};

class _Receiver extends S4Receiver {
  Set<String>? peers;
  int stops = 0;
  @override
  Future<void> configure({
    required InternetAddress bindAddress,
    required int port,
    required Set<InternetAddress> allowedPeers,
    required Uri locationOrigin,
  }) async {
    expect(bindAddress.address, '192.168.241.8');
    expect(port, 18080);
    expect(locationOrigin.toString(), 'https://venue.example');
    peers = allowedPeers.map((p) => p.address).toSet();
  }

  @override
  Future<void> stop() async {
    stops++;
  }
}

class _Venue {
  _Venue(this.directory) {
    job['validUntil'] = now.add(const Duration(seconds: 45)).toIso8601String();
  }
  DateTime now = DateTime.utc(2026, 12, 8);
  Duration authenticationDelay = Duration.zero;
  int logins = 0;
  S4PublicationException? loginError;
  final Directory directory;
  final receiver = _Receiver();
  Map<String, dynamic>? binding = {
    'locationId': _location,
    'installationId': _installation,
    'playerUrl': _player,
    'displays': [_display],
    'receiverAddress': '192.168.241.8',
    'receiverPort': 18080,
    'receiverOrigin': 'https://venue.example',
  };
  final job = <String, dynamic>{
    ..._display,
    'locationId': _location,
    'installationId': _installation,
    'playerUrl': _player,
    'pin': '9876',
    'requestId': _request,
  };
  final paths = <String>[], receipts = <String>[];
  final observations = <Object?>[];
  int sends = 0;
  int probes = 0;
  final addressed = <int>[];
  bool loseReceipt = false;
  bool offerJob = true;
  String state = 'ready';

  SignageBridge bridge() => SignageBridge(
    location: _location,
    directory: directory,
    now: () => now,
    receiver: receiver,
    post: (path, payload) async {
      paths.add(path);
      switch (path) {
        case '$_api/config':
          expect(payload, isEmpty);
          return {'binding': binding};
        case '$_api/pull':
          observations.add(payload['readiness']);
          return {'publication': offerJob ? job : null};
        case _retiredComplete:
          expect(payload, {'status': 'sent'});
          throw const SignageReceiptRetired();
        case _complete:
          expect(payload.keys, ['status']);
          receipts.add(payload['status'] as String);
          if (loseReceipt) {
            loseReceipt = false;
            throw const SocketException('receipt response lost');
          }
          return {'ok': true};
        default:
          throw StateError('Unexpected endpoint $path');
      }
    },
    check:
        ({
          required host,
          required expectedWiredMac,
          required mdcId,
          required tls,
        }) async {
          expect((host, expectedWiredMac, tls), (_host, _mac, true));
          addressed.add(mdcId);
          probes++;
          return state;
        },
    publish:
        ({
          required host,
          required expectedWiredMac,
          required mdcId,
          required layoutOrientation,
          required operatorPin,
          required playerUrl,
          required tls,
          required beforeTransfer,
        }) async {
          expect(
            (host, expectedWiredMac, operatorPin, playerUrl.toString(), tls),
            (_host, _mac, '9876', _player, true),
          );
          addressed.add(mdcId);
          expect(
            layoutOrientation.name,
            job['layoutOrientation'] ?? 'landscape',
          );
          logins++;
          if (loginError case final error?) throw error;
          now = now.add(authenticationDelay);
          await beforeTransfer();
          // The process could disappear at this exact point.
          expect(
            await File('${directory.path}/$_request.pending').exists(),
            isTrue,
          );
          sends++;
        },
  );
}

void main() {
  late Directory base;
  late _Venue venue;
  setUp(() async {
    base = await Directory.systemTemp.createTemp('chimera-signage-test-');
    venue = _Venue(
      SignageBridge.journal(base, 'org-a', _location, 'companion-a'),
    );
  });
  tearDown(() => base.delete(recursive: true));

  test(
    'only the commissioned binding addresses readiness and publication',
    () async {
      venue.binding!['displays'] = [
        {..._display, 'mdcId': 224},
      ];
      venue.job['mdcId'] = 1;
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      expect(venue.addressed, [224, 224]);
      expect(venue.sends, 1);
    },
  );
  for (final orientation in ['portrait', 'landscape']) {
    test('publishes the matched $orientation layout', () async {
      venue.binding!['displays'] = [
        {..._display, 'layoutOrientation': orientation},
      ];
      venue.job['layoutOrientation'] = orientation;
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      expect(venue.sends, 1);
    });
  }
  test(
    'refuses stale landscape job after commissioning a portrait layout',
    () async {
      venue.binding!['displays'] = [
        {..._display, 'layoutOrientation': 'portrait'},
      ];
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      expect(venue.receipts, ['display-identity-mismatch']);
      expect(venue.logins, 0);
    },
  );
  for (final invalid in <Object?>[-1, 225, '1', null, 1.5]) {
    test('rejects invalid commissioned MDC address $invalid', () async {
      venue.binding!['displays'] = [
        {..._display, 'mdcId': invalid},
      ];
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await expectLater(bridge.tick(), throwsFormatException);
      expect(venue.addressed, isEmpty);
    });
  }
  test(
    'reports configured display readiness and acknowledges the matching publication',
    () async {
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await Future.wait([bridge.tick(), bridge.tick()]);
      expect(venue.paths, ['$_api/config', '$_api/pull', _complete]);
      expect(venue.receiver.peers, {_host});
      expect(venue.probes, 1);
      expect(venue.addressed, [0, 0]);
      expect(venue.observations, [
        [
          {'nativeId': _nativeId, 'state': 'ready'},
        ],
      ]);
      expect(venue.sends, 1);
      expect(venue.receipts, ['sent']);
      expect(
        await File('${venue.directory.path}/$_request.done').readAsString(),
        'sent',
      );
    },
  );

  test(
    'sends fresh non-ready observations when ERP withholds a publication',
    () async {
      venue.offerJob = false;
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      for (final state in [
        'busy',
        'blocked',
        'unreachable',
        'identity-mismatch',
      ]) {
        venue.state = state;
        await bridge.tick();
        expect(venue.observations.last, [
          {'nativeId': _nativeId, 'state': state},
        ]);
      }
      expect(venue.probes, 4);
      expect(venue.sends, 0);
      expect(venue.receipts, isEmpty);
    },
  );
  test(
    'a lost completion response survives restart and repeated delivery without another transfer',
    () async {
      venue.loseReceipt = true;
      final original = venue.bridge();
      await expectLater(original.tick(), throwsA(isA<SocketException>()));
      await original.close();
      expect(
        await File('${venue.directory.path}/$_request.pending').readAsString(),
        'sent',
      );
      final restarted = venue.bridge();
      addTearDown(restarted.close);
      await restarted.tick();
      expect(venue.paths.sublist(3), [
        '$_api/config',
        _complete,
        '$_api/pull',
        _complete,
      ]);
      expect(venue.receipts, ['sent', 'sent', 'sent']);
      expect(venue.sends, 1);
    },
  );

  test(
    'an interrupted reservation is reported as uncertain before fetching more work',
    () async {
      await venue.directory.create(recursive: true);
      final pending = File('${venue.directory.path}/$_request.pending');
      await pending.create();
      final restarted = venue.bridge();
      addTearDown(restarted.close);
      await restarted.tick();
      expect(venue.paths, ['$_api/config', _complete, '$_api/pull', _complete]);
      expect(venue.receipts, ['uncertain', 'uncertain']);
      expect(await pending.exists(), isFalse);
      expect(venue.sends, 0);
    },
  );

  test(
    'a retired receipt keeps its local result and allows the next job',
    () async {
      await venue.directory.create(recursive: true);
      final old = File('${venue.directory.path}/$_retiredRequest.pending');
      await old.writeAsString('sent', flush: true);
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      expect(venue.paths, [
        '$_api/config',
        _retiredComplete,
        '$_api/pull',
        _complete,
      ]);
      expect(
        await File(
          '${venue.directory.path}/$_retiredRequest.done',
        ).readAsString(),
        'sent',
      );
      expect(await old.exists(), isFalse);
      expect(venue.sends, 1);
      expect(venue.receipts, ['sent']);
    },
  );
  test(
    'an expired publication is rejected before contacting the panel for authentication',
    () async {
      venue.job['validUntil'] = venue.now
          .subtract(const Duration(seconds: 1))
          .toIso8601String();
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      expect(venue.logins, 0);
      expect(venue.sends, 0);
      expect(venue.receipts, ['display-blocked']);
    },
  );
  test(
    'a claim that expires during authentication cannot start sending',
    () async {
      venue.authenticationDelay = const Duration(minutes: 1);
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      expect(venue.logins, 1);
      expect(venue.sends, 0);
      expect(venue.receipts, ['display-blocked']);
    },
  );

  test(
    'a rejected operator PIN is reported as blocked before file transfer',
    () async {
      venue.loginError = const S4PublicationException('authentication-failed');
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      expect(venue.logins, 1);
      expect(venue.sends, 0);
      expect(venue.receipts, ['display-blocked']);
      await bridge.tick();
      expect(venue.logins, 1);
    },
  );

  for (final mismatch in <String, Object>{
    'locationId': 'location-b',
    'installationId': 'installation-b',
    'nativeId': 'display-b',
    'displayIp': '192.168.241.10',
    'displayMac': '02:aa:bb:cc:dd:ff',
    'tls': false,
    'playerUrl': 'https://other.example/player/',
  }.entries) {
    test('rejects a job with mismatched ${mismatch.key}', () async {
      venue.job[mismatch.key] = mismatch.value;
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      expect(venue.sends, 0);
      expect(venue.receipts, ['display-identity-mismatch']);
    });
  }
  test(
    'an invalid binding location fails closed before probing a display',
    () async {
      venue.binding!['locationId'] = 'another-location';
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await expectLater(bridge.tick(), throwsFormatException);
      expect(venue.paths, ['$_api/config']);
      expect(venue.probes, 0);
      expect(venue.receiver.peers, isNull);
      expect(venue.receiver.stops, 1);
    },
  );
  test(
    'null binding disables the receiver and skips publication polling',
    () async {
      venue.binding = null;
      final bridge = venue.bridge();
      addTearDown(bridge.close);
      await bridge.tick();
      await bridge.tick();
      expect(venue.paths, ['$_api/config']);
      expect(venue.sends, 0);
      expect(venue.probes, 0);
      expect(venue.receiver.stops, 1);
      expect(await venue.directory.exists(), isFalse);
    },
  );
}
