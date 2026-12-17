import 'dart:convert';
import 'dart:io';
import 'package:chimera_companion/erp_commands.dart';
import 'package:chimera_companion/hardware/command_journal.dart';
import 'package:chimera_companion/local_bridge.dart';
import 'package:chimera_companion/security/offline_grant.dart';
import 'package:chimera_companion/security/offline_session.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'signed_http_authorization_test.dart'
    show SigningFixture, BridgeFiscalFixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const equipment = '592ba893-83eb-451a-b726-e61eb7ab622a';
  final authority = SigningFixture(40), deviceKey = SigningFixture(41);
  final mutation = {
    'settingId': 'operator',
    'selector': {'number': 1},
    'confirmed': true,
    'values': {'name': 'synthetic private name', 'password': '8X2!'},
  };
  late Directory directory;
  late OfflineSession security;
  late DateTime now;
  late BridgeFiscalFixture device;
  late LocalBridge bridge;
  late ErpCommands client;
  final items = <Map<String, dynamic>>[];
  final envelopes = <Map<String, Object?>>[];
  var failAck = false;
  Map<String, dynamic> lastResult() =>
      jsonDecode(envelopes.last['message'] as String);

  LocalBridge makeBridge() => LocalBridge(
    journal: CommandJournal(File('${directory.path}/journal')),
    security: security,
    deviceFactory: (_) => device,
  );
  ErpCommands makeClient() => bridge.managementClient(
    sign: deviceKey.sign,
    post: (path, body) async {
      if (path.endsWith('/pull')) {
        expect(body['erpSettingsVersion'], 1);
        final pulled = items.toList();
        items.clear();
        return {'commands': pulled};
      }
      expect(path, '/api/devices/companion/management/fiscal-settings/result');
      expect(body.keys, unorderedEquals(['message', 'signature']));
      expect(
        OfflineGrantVerifier(
          keys: {},
          org: 'org',
          location: 'place',
          companion: 'comp',
        ).verifySignature(
          deviceKey.jwk,
          body['message'] as String,
          body['signature'] as String,
        ),
        isTrue,
      );
      envelopes.add(body);
      if (failAck) throw const SocketException('Lost signed acknowledgement');
      return {'accepted': true};
    },
  );

  final ids = <String, String>{};
  String commandId(String label) => ids.putIfAbsent(
    label,
    () =>
        '8bd5b05a-a3fb-4000-8000-${(ids.length + 1).toString().padLeft(12, '0')}',
  );
  void claim(
    String label,
    String operation,
    Map<String, dynamic> payload, {
    Map<String, dynamic> overrides = const {},
  }) {
    final id = commandId(label);
    final seconds = now.millisecondsSinceEpoch ~/ 1000;
    final claims = {
      'iss': 'chimera-companion',
      'kind': 'erp',
      'org': 'org',
      'location': 'place',
      'aud': 'comp',
      'sub': 'manager',
      'pos': 'erp',
      'companion': 'comp',
      'version': 1,
      'commandId': id,
      'operations': [operation],
      'payloadHash': hardwarePayloadHash(payload),
      'iat': seconds,
      'nbf': seconds,
      'exp': seconds + 120,
      'dispatch': true,
      'equipment': '192.168.1.20:9100',
      'equipmentId': equipment,
      'equipmentVersion': 3,
      'equipmentModel': 'tremolM20',
      'peer': {'jwk': deviceKey.jwk},
      'cnf': {'jwk': deviceKey.jwk},
      ...overrides,
    };
    items.add({
      'id': id,
      'operation': operation,
      'payload': payload,
      'ticket': authority.token(claims),
    });
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('remote-settings-');
    FlutterSecureStorage.setMockInitialValues({
      'local_hardware_v1': '{"host":"192.168.1.20"}',
    });
    now = DateTime.now();
    device = BridgeFiscalFixture();
    failAck = false;
    items.clear();
    envelopes.clear();
    security = OfflineSession(
      file: File('${directory.path}/trust'),
      org: 'org',
      location: 'place',
      companion: 'comp',
      identity: deviceKey,
      now: () => now,
    );
    await security.restore();
    await security.updateTrust({
      'signing_keys': [
        {...authority.jwk, 'kid': 'fixture-authority'},
      ],
      'peers': [],
      'equipment': [
        {
          'id': equipment,
          'version': 3,
          'host': '192.168.1.20',
          'port': 9100,
          'kind': 'ecr',
          'companion_id': 'comp',
        },
      ],
    });
    bridge = makeBridge();
    client = makeClient();
  });
  tearDown(() async {
    await bridge.close();
    await directory.delete(recursive: true);
  });

  test(
    'signed ERP service tickets allow only parameterless status or version',
    () {
      Map<String, dynamic> verify(Map<String, dynamic> payload) {
        claim('service', 'rawEcr', payload);
        final item = items.removeLast();
        return security.verifyErp(item['ticket'] as String, payload);
      }

      for (final code in [0x20, 0x21]) {
        expect(verify({'command': code, 'data': []})['operations'], ['rawEcr']);
      }
      for (final payload in <Map<String, dynamic>>[
        {'command': 0x48, 'data': []},
        {
          'command': 0x20,
          'data': [1],
        },
        {'command': 0x21, 'data': [], 'extra': true},
        {'command': 32.0, 'data': []},
        {'command': 0x20},
        {'command': 0x21, 'data': 'payload'},
      ]) {
        expect(() => verify(payload), throwsFormatException);
      }
      expect(device.settingWrites, 0);
    },
  );

  test(
    'signed poll returns the catalog and only readable register fields to the dedicated endpoint',
    () async {
      claim('catalog', 'fiscalSettingsCatalog', {});
      await client.poll();
      expect(lastResult()['settingsCatalog'], isNotEmpty);
      claim('read', 'fiscalSettingsRead', {
        'settingId': 'operator',
        'selector': {'number': 1},
      });
      await client.poll();
      expect(lastResult(), {
        'commandId': commandId('read'),
        'operation': 'fiscalSettingsRead',
        'equipmentId': equipment,
        'outcome': 'succeeded',
        'settingValues': {'name': 'synthetic readback'},
      });
      expect(envelopes.last['message'], isNot(contains('w9X!')));
      expect(device.settingWrites, 0);
    },
  );

  test(
    'lost acknowledgement repeats exact signed bytes; restart, conflict and recovery cannot reprogram',
    () async {
      claim('write', 'fiscalSettingsWrite', mutation);
      failAck = true;
      await client.poll();
      expect(device.settingWrites, 1);
      expect(lastResult()['outcome'], 'succeeded');
      final original = envelopes.single;
      failAck = false;
      await client.poll();
      expect(envelopes.last, original);
      expect(device.settingWrites, 1);
      await bridge.close();
      bridge = makeBridge();
      client = makeClient();
      claim('write', 'fiscalSettingsWrite', mutation);
      await client.poll();
      expect(lastResult()['outcome'], 'succeeded');
      claim('write', 'fiscalSettingsWrite', {
        ...mutation,
        'values': {'name': 'changed'},
      });
      await client.poll();
      expect(lastResult()['outcome'], isNot('succeeded'));
      claim(
        'unclaimed',
        'fiscalSettingsWrite',
        mutation,
        overrides: {'dispatch': false},
      );
      await client.poll();
      expect(lastResult()['outcome'], 'unknown');
      expect(device.settingWrites, 1);
      final persisted = await File('${directory.path}/journal').readAsString();
      for (final secret in ['synthetic private name', '8X2!']) {
        expect(persisted, isNot(contains(secret)));
        expect(envelopes.toString(), isNot(contains(secret)));
      }
    },
  );

  test(
    'scope, endpoint, credential, payload and short-lived dispatch are enforced',
    () async {
      for (final mismatch in [
        {'equipmentId': '592ba893-83eb-451a-b726-e61eb7ab6229'},
        {'equipmentVersion': 4},
        {'equipmentModel': 'tremolFp21'},
        {'equipment': 'other:9100'},
      ]) {
        claim(
          'wrong-equipment',
          'fiscalSettingsWrite',
          mutation,
          overrides: mismatch,
        );
        await client.poll();
        expect(lastResult()['outcome'], 'rejected');
      }
      for (final invalid in [
        {
          'cnf': {'jwk': authority.jwk},
        },
        {'exp': now.millisecondsSinceEpoch ~/ 1000 + 121},
        {'sub': ''},
        {'kind': 'operator'},
        {'location': 'foreign'},
        {'equipmentVersion': 0},
        {'equipmentModel': 'datecsDp25'},
        {'equipmentModel': null},
        {'commandId': 'invalid-uuid'},
        {'version': 2},
        {'payloadHash': hardwarePayloadHash({})},
      ]) {
        claim('invalid', 'fiscalSettingsWrite', mutation, overrides: invalid);
        await expectLater(client.poll(), throwsFormatException);
      }
      claim('unsigned-confirm', 'fiscalSettingsWrite', {
        ...mutation,
        'confirmed': false,
      });
      await expectLater(client.poll(), throwsFormatException);
      claim('expire', 'fiscalSettingsWrite', mutation);
      now = now.add(const Duration(seconds: 121));
      await expectLater(client.poll(), throwsFormatException);
      expect(device.settingWrites, 0);
    },
  );

  test(
    'ERP writes observe the same drawer and unsettled sale checks as POS',
    () async {
      const storage = FlutterSecureStorage();
      await storage.write(
        key: 'cash_drawer_count_v1',
        value: '{"operatorId":"alice"}',
      );
      claim('count', 'fiscalSettingsWrite', mutation);
      await client.poll();
      expect(lastResult()['outcome'], 'rejected');
      await storage.delete(key: 'cash_drawer_count_v1');
      await storage.write(
        key: 'sale_admission_fixture',
        value: jsonEncode({'equipmentId': device.id, 'saleId': 'pending'}),
      );
      claim('pending', 'fiscalSettingsWrite', mutation);
      await client.poll();
      expect(lastResult()['outcome'], 'rejected');
      expect(device.settingWrites, 0);
    },
  );
}
