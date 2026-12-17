import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chimera_companion/hardware/command_journal.dart';
import 'package:chimera_companion/hardware/fiscal_device.dart';
import 'package:chimera_companion/hardware/fp21_bluetooth_link.dart';
import 'package:chimera_companion/hardware/tremol_protocol.dart';
import 'package:chimera_companion/local_bridge.dart';
import 'package:chimera_companion/security/offline_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'adapters_test.dart' show TremolPeer;
import 'signed_http_authorization_test.dart' show SigningFixture;

// Use the production POS command path through the native serial channel. The
// simulated register is non-VAT-registered and has several zero-rate classes.
class _Register {
  final peer = TremolPeer()..operatorName = 'Alice';
  final opened = <String>[];
  final closed = <int>[];
  final frames = <int>[];
  Uint8List? reply;
  String department = 'C';
  bool loseClose = false;
  bool loseCounterAfterClose = false;
  int receiptCount = 0;
  bool loseStatus = false;

  Future<Object?> handle(MethodCall call) async {
    final args = call.arguments as Map;
    switch (call.method) {
      case 'open':
        expect(opened.length, closed.length);
        opened.add(args['id'] as String);
        return opened.length;
      case 'close':
        closed.add(args['session'] as int);
        return null;
      case 'read':
        final bytes = reply;
        reply = null;
        if (bytes == null) throw PlatformException(code: 'DISCONNECT');
        return bytes;
      case 'write':
        final request = args['bytes'] as Uint8List;
        if (request.length == 1) {
          expect(request.single, 9);
          reply = Uint8List.fromList([0x40]);
          return null;
        }
        final code = request[3];
        frames.add(code);
        if (code == 0x38) receiptCount++;
        if (code == 0x38 && loseClose) return null;
        if (code == 0x71 && loseCounterAfterClose && receiptCount > 0) {
          return null;
        }
        if (code == 0x20 && loseStatus) return null;
        final data = switch (code) {
          0x60 => 'TEST0000001',
          0x71 => '${receiptCount.toString().padLeft(4, '0')};${(30 + receiptCount).toString().padLeft(7, '0')}',
          0x73 => '12-12-2026;  16;   1;',
          0x62 => '0.00%;0.00%;0.00%;0.00%;0.00%;',
          0x69 => 'V;12345678;0',
          0x67 => '01;Coffee;$department;0;0;0;0;0.00;0;0',
          _ => null,
        };
        reply = Uint8List.fromList(
          data == null
              ? await peer.exchange(request, TremolProtocol.frameLength)
              : TremolProtocol.encode(request[2], code, ascii.encode(data)),
        );
        return null;
      default:
        fail('Unexpected transport action ${call.method}');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('chimera/fiscal-serial');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const settings = {
    'model': 'tremolFp21',
    'transport': 'bluetooth',
    'deviceId': 'AA:BB:CC:DD:EE:FF',
    'operator': '1',
    'password': '0001',
    'cashCode': '0',
    'cardCode': '1',
  };
  final identity = SigningFixture(12);
  late LocalBridge bridge;
  late _Register register;
  late Directory dir;
  setUp(() async {
    register = _Register();
    messenger.setMockMethodCallHandler(channel, register.handle);
    final device = FiscalDevice.fromSettings(settings);
    final suffix = CommandJournal.fingerprint(device.id, 'operatorLogin', {});
    FlutterSecureStorage.setMockInitialValues({
      'local_hardware_v1': jsonEncode(settings),
      'operator_active_$suffix': jsonEncode({'operatorId': 'alice'}),
    });
    dir = await Directory.systemTemp.createTemp('fp21-link-');
    final security = OfflineSession(
      file: File('${dir.path}/trust'),
      org: 'org',
      location: 'test',
      companion: 'ecr',
      identity: identity,
    );
    await security.restore();
    await security.updateTrust({
      'signing_keys': [],
      'peers': [],
      'equipment': [
        {
          'kind': 'ecr',
          'host': device.connection.target.key,
          'port': 0,
          'companion_id': 'ecr',
          'public_jwk': identity.jwk,
        },
      ],
    });
    bridge =
        LocalBridge(
            journal: CommandJournal(File('${dir.path}/journal')),
            security: security,
          )
          ..companionId = 'ecr'
          ..locationId = 'test';
  });
  tearDown(() async {
    await bridge.close();
    messenger.setMockMethodCallHandler(channel, null);
    await dir.delete(recursive: true);
    expect(
      register.closed,
      List.generate(register.opened.length, (i) => i + 1),
    );
  });

  Future<Map<String, dynamic>> prepare(
    String method, {
    int paid = 2000,
    Map<String, Object> adjustment = const {},
    bool expectRejected = false,
    List<Map<String, Object>>? lines,
  }) async {
    const actor = {
      'operatorId': 'alice',
      'operatorName': 'Alice',
      'posId': 'pos',
      'checkoutPolicy': {'card_mode': 'external'},
    };
    final facts = {
      'currency': 'RON',
      'paymentMethod': method,
      'totalMinor': paid,
      'lines': lines ?? [
        {
          'name': 'Coffee',
          'quantity': '1',
          'unitPriceMinor': paid,
          'grossTotalMinor': paid,
          ...adjustment,
          'vatRate': 0,
        },
      ],
    };
    final status = await bridge.run('status', 'probe', {});
    expect(status['ecrReady'], isTrue);
    final admitted = await bridge.run('saleAuthorize', 'sale', {
      ...actor,
      'saleId': 'sale',
      'receiptJson': jsonEncode(facts),
      'lifecycleVersion': 1,
      'receiptPreflightVersion': 1,
      'authorizationExpires': DateTime.now()
          .add(const Duration(minutes: 10))
          .millisecondsSinceEpoch,
    });
    if (expectRejected) {
      expect(admitted['outcome'], 'rejected');
      return admitted;
    }
    expect(
      admitted['outcome'],
      'succeeded',
      reason: admitted['message'] as String?,
    );
    final json = jsonEncode({
      ...admitted,
      'companion': 'ecr',
      'operatorId': 'alice',
      'posId': 'pos',
      'commandId': 'sale',
      'operation': 'saleAuthorize',
    });
    final confirmation = {
      'saleId': 'sale',
      'operatorId': 'alice',
      'amountMinor': paid,
      'currency': 'RON',
      'confirmed': true,
    };
    if (method == 'card') {
      final result = await bridge.run('saleExternalPaymentConfirm', 'confirm', {
        ...actor,
        ...confirmation,
      });
      expect(result['outcome'], 'succeeded');
    }
    return {
      ...facts,
      ...actor,
      'saleId': 'sale',
      'saleAuthorization': {
        'resultJson': json,
        'signature': identity.signature(json),
      },
      if (method == 'card') 'externalPaymentConfirmation': confirmation,
    };
  }

  test('long FP21 names and options stay with their own discounted drink', () async {
    const name = 'Midnight Caramel Latte · Grande';
    expect(name.length, 31);
    final payload = await prepare('cash', lines: [
      {
        'name': name,
        'quantity': '1',
        'originalUnitPriceMinor': 1100,
        'discountMinor': 100,
        'unitPriceMinor': 1000,
        'grossTotalMinor': 1000,
        'vatRate': 0,
        'customizations': [
          {'group': 'Lapte', 'value': 'Ovăz'},
          {'group': 'Cafea', 'value': 'Fără cofeină'},
        ],
      },
      {
        'name': 'Latte',
        'quantity': '1',
        'unitPriceMinor': 1000,
        'grossTotalMinor': 1000,
        'vatRate': 0,
        'customizations': [
          {'group': 'Lapte', 'value': 'Soia'},
        ],
      },
    ]);
    final result = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(result['outcome'], 'succeeded');
    final replay = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(replay['receiptNumber'], result['receiptNumber']);
    expect([
      for (final r in register.peer.requests)
        if (r[3] == 0x31 || r[3] == 0x37)
          (r[3], latin1.decode(r.sublist(4, r.length - 3))),
    ], [
      (0x31, "${'Midnight Caramel Latte Grande'.padRight(36)};C;11.00*1:-1.00"),
      (0x37, '  - Lapte: Ovaz'),
      (0x37, '  - Cafea: Fara cofeina'),
      (0x31, "${'Latte'.padRight(36)};C;10.00*1"),
      (0x37, '  - Lapte: Soia'),
    ]);
    expect(register.frames.where((x) => x == 0x35), hasLength(1));
    expect(register.receiptCount, 1);
    expect(((payload['lines'] as List).first as Map)['name'], name);
  });

  test('FP21 wraps long names and option values on printable byte boundaries', () async {
    final name = 'É' * 31;
    final value = 'A' * 81;
    final payload = await prepare('cash', adjustment: {
      'name': name,
      'customizations': [
        {'group': 'Opțiune', 'value': value},
      ],
    });
    final result = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(result['outcome'], 'succeeded');
    final sale = register.peer.requests.singleWhere((r) => r[3] == 0x31);
    expect(latin1.decode(sale.sublist(4, sale.length - 3)),
        "${'É' * 30}      ;C;20.00*1");
    final notes = [
      for (final r in register.peer.requests)
        if (r[3] == 0x37) latin1.decode(r.sublist(4, r.length - 3)),
    ];
    expect(notes.first, '  É');
    expect(notes[1], '  - Optiune:');
    expect(notes.skip(2).map((text) => text.trim()).join(), value);
    expect(notes.every((text) => text.length <= 40), isTrue);
    expect(register.receiptCount, 1);
  });

  test('the original customization is bound to the sale authorization', () async {
    final payload = await prepare('cash', adjustment: {
      'customizations': [
        {'group': 'Milk', 'value': 'Oat'},
      ],
    });
    final line = (payload['lines'] as List).single as Map;
    line['customizations'] = [{'group': 'Milk', 'value': 'Soy'}];
    await expectLater(
      bridge.run('fiscalReceipt', 'sale', payload),
      throwsFormatException,
    );
    expect(register.frames, isNot(contains(0x30)));
  });

  test('missing customization acknowledgement never repeats a sale', () async {
    final payload = await prepare('cash', adjustment: {
      'customizations': [
        {'group': 'Milk', 'value': 'Oat'},
      ],
    });
    register.peer.loseOn = 0x37;
    final first = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(first['outcome'], 'unknown');
    register.peer.loseOn = null;
    final retry = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(retry['outcome'], 'unknown');
    for (final code in [0x30, 0x31, 0x37]) {
      expect(register.frames.where((frame) => frame == code), hasLength(1));
    }
    expect(register.frames, isNot(contains(0x35)));
    expect(register.receiptCount, 0);
  });

  test('FP21 validates every customization before opening the receipt', () async {
    await prepare('card', adjustment: {
      'customizations': [
        {'group': 'Milk', 'value': 'Oat\nTOTAL 0'},
      ],
    }, expectRejected: true);
    expect(register.frames, isNot(contains(0x30)));
    expect(register.frames, isNot(contains(0x35)));
  });

  test('an allocated reduction applies once to the whole quantity', () async {
    register.peer.subtotal = '19.34';
    final payload = await prepare(
      'cash',
      paid: 1934,
      adjustment: {
        'quantity': '2',
        'unitPriceMinor': 967,
        'originalUnitPriceMinor': 1000,
        'discountMinor': 66,
      },
    );
    final result = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(result['outcome'], 'succeeded');
    final sale = register.peer.requests.singleWhere((r) => r[3] == 0x31);
    expect(
      ascii.decode(sale.sublist(4, sale.length - 3)),
      endsWith(';C;10.00*2:-0.66'),
    );
  });

  for (final adjustment in [
    {'originalUnitPriceMinor': 1700},
    {'discountMinor': 1695},
    {'originalUnitPriceMinor': 1700, 'discountMinor': 1694},
    {'originalUnitPriceMinor': 1000005, 'discountMinor': 1000000},
  ]) {
    test('invalid discount $adjustment fails before card or receipt', () async {
      await prepare(
        'card',
        paid: 5,
        adjustment: adjustment,
        expectRejected: true,
      );
      expect(register.frames, isNot(contains(0x30)));
      expect(register.frames, isNot(contains(0x35)));
    });
  }

  test(
    'a signed reduction cannot change even if the total is unchanged',
    () async {
      final payload = await prepare(
        'card',
        paid: 5,
        adjustment: {'originalUnitPriceMinor': 1700, 'discountMinor': 1695},
      );
      final line = (payload['lines'] as List).single as Map;
      line['originalUnitPriceMinor'] = 1800;
      line['discountMinor'] = 1795;
      await expectLater(
        bridge.run('fiscalReceipt', 'sale', payload),
        throwsFormatException,
      );
      expect(register.frames, isNot(contains(0x30)));
    },
  );

  for (final method in ['cash', 'card']) {
    test(
      'FP21 prints the original price and one exact reduction for $method',
      () async {
        register.peer.subtotal = '0.05';
        final payload = await prepare(
          method,
          paid: 5,
          adjustment: {'originalUnitPriceMinor': 1700, 'discountMinor': 1695},
        );
        final result = await bridge.run('fiscalReceipt', 'sale', payload);
        expect(result['outcome'], 'succeeded');
        final sale = register.peer.requests.singleWhere((r) => r[3] == 0x31);
        expect(
          ascii.decode(sale.sublist(4, sale.length - 3)),
          endsWith(';C;17.00*1:-16.95'),
        );
        final tender = register.peer.requests.singleWhere((r) => r[3] == 0x35);
        expect(
          ascii.decode(tender.sublist(4, tender.length - 3)),
          contains(';0.05;'),
        );
        expect(register.frames.where((x) => x == 0x38), hasLength(1));
        expect(register.opened, hasLength(1));
      },
    );

    test(
      'FP21 Bluetooth $method reuses one connection while rechecking operator and VAT before printing',
      () async {
        final payload = await prepare(method);
        final result = await bridge.run('fiscalReceipt', 'sale', payload);
        expect(
          result['outcome'],
          'succeeded',
          reason: result['message'] as String?,
        );
        for (final code in [0x6a, 0x62, 0x69, 0x67]) {
          expect(register.frames.where((x) => x == code), hasLength(2));
        }
        for (final code in [0x30, 0x31, 0x35, 0x38]) {
          expect(register.frames.where((x) => x == code), hasLength(1));
        }
        expect(register.frames, isNot(contains(0x37)));
        expect(
          register.frames.where((x) => x == 0x2a),
          hasLength(method == 'cash' ? 1 : 0),
        );
        expect(register.opened, hasLength(1));
      },
    );
  }

  test('FP21 prints no internal text and a repeated sale stays single', () async {
    final payload = await prepare('cash');
    final result = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(result['outcome'], 'succeeded');
    expect(register.frames, isNot(contains(0x37)));
    expect(result['receiptNumber'], '0000031');
    final replay = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(replay['outcome'], 'succeeded');
    expect(replay['receiptNumber'], result['receiptNumber']);
    for (final code in [0x30, 0x31, 0x35, 0x38, 0x2a]) {
      expect(register.frames.where((frame) => frame == code), hasLength(1));
    }
  });

  test('FP21 recovers a confirmed close after restart using only reads', () async {
    final payload = await prepare('cash');
    register.loseCounterAfterClose = true;
    final result = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(result['outcome'], 'unknown');
    expect(register.frames, isNot(contains(0x37)));
    final sent = register.frames.length;
    await bridge.close();
    bridge = LocalBridge(journal: CommandJournal(File('${dir.path}/journal')))
      ..companionId = 'ecr'
      ..locationId = 'test';
    register.loseCounterAfterClose = false;
    final recovered = await bridge.run('fiscalReceipt', 'sale', {
      ...payload,
      'recoveryOnly': true,
    });
    expect(recovered['outcome'], 'succeeded');
    expect(recovered['receiptNumber'], '0000031');
    // The bridge also polls read-only status (20h) after each request.
    expect(register.frames.skip(sent).where((code) => code != 0x20),
        [0x60, 0x71, 0x73]);
    final afterRead = register.frames.length;
    final repeated = await bridge.run('fiscalReceipt', 'sale', payload);
    expect(repeated['reference'], recovered['reference']);
    expect(register.frames.skip(afterRead), everyElement(0x20));
    expect(register.receiptCount, 1);
    expect(register.frames, isNot(contains(0x2a)));
  });

  test(
    'a confirmed external card cannot print with a changed department VAT class',
    () async {
      final payload = await prepare('card');
      register.department = 'B';
      await expectLater(
        bridge.run('fiscalReceipt', 'sale', payload),
        throwsFormatException,
      );
      expect(register.frames, isNot(contains(0x30)));
      expect(register.frames.where((x) => x == 0x67), hasLength(2));
    },
  );

  test(
    'a lost closing ACK discards the socket and recovery never prints again',
    () async {
      final payload = await prepare('cash');
      register.loseClose = true;
      final result = await bridge.run('fiscalReceipt', 'sale', payload);
      expect(result['outcome'], 'unknown');
      expect(register.closed, contains(1));
      final replay = await bridge.run('fiscalReceipt', 'sale', {
        ...payload,
        'recoveryOnly': true,
      });
      expect(replay['outcome'], 'unknown');
      register.loseClose = false;
      final retry = await bridge.run('fiscalReceipt', 'sale', payload);
      expect(retry['outcome'], 'unknown');
      expect(register.frames, isNot(contains(0x37)));
      expect(register.frames.where((x) => x == 0x30), hasLength(1));
      expect(register.frames.where((x) => x == 0x35), hasLength(1));
      expect(register.frames.where((x) => x == 0x38), hasLength(1));
      expect(register.frames, isNot(contains(0x2a)));
    },
  );

  const dailyCheck = {
    'operatorId': 'alice',
    'posId': 'pos',
    'checkoutPolicy': {'z_enabled': true, 'z_block_sales': true},
  };

  test('daily Z reminders read live activity on the same connection', () async {
    await bridge.run('status', 'first', {});
    final clear = await bridge.run('fiscalPolicy', 'clear', dailyCheck);
    expect(clear['outcome'], 'succeeded');
    expect((clear['fiscalPolicy'] as Map)['blocked'], false);

    // The FP21 now reports activity that Companion has not observed locally.
    register.peer.statusBytes[1] |= 8;
    final changed = await bridge.run('fiscalPolicy', 'changed', dailyCheck);
    expect(changed['outcome'], 'succeeded');
    expect((changed['fiscalPolicy'] as Map)['blocked'], true);
    expect((changed['fiscalPolicy'] as Map)['uncertain'], true);
    await bridge.run('status', 'after', {});
    expect(register.frames, everyElement(0x20));
    expect(register.closed, isEmpty);
    expect(register.opened, hasLength(1));
  });

  test(
    'a reminder between card confirmation and receipt keeps the link',
    () async {
      final payload = await prepare('card');
      final reminder = await bridge.run('fiscalPolicy', 'daily', dailyCheck);
      expect(reminder['outcome'], 'succeeded');
      final result = await bridge.run('fiscalReceipt', 'sale', payload);
      expect(result['outcome'], 'succeeded');
      expect(register.frames.where((x) => x == 0x38), hasLength(1));
      expect(register.frames.where((x) => x == 0x62), hasLength(2));
      expect(register.opened, hasLength(1));
    },
  );

  test('printing an X report takes exclusive use of the port', () async {
    await bridge.run('status', 'first', {});
    expect(register.closed, isEmpty);
    final result = await bridge.run('xReport', 'report', {});
    expect(result['outcome'], 'succeeded');
    expect(register.closed.take(2), [1, 2]);
    expect(register.frames.where((x) => x == 0x7c), hasLength(1));
    expect(register.frames, isNot(contains(0x30)));
  });

  test('a broken link is only reopened by a new status request', () async {
    await bridge.run('status', 'first', {});
    register.loseStatus = true;
    expect((await bridge.run('status', 'lost', {}))['ecrReady'], false);
    expect(register.opened, hasLength(1));
    expect(register.closed, [1]);
    register.loseStatus = false;
    expect((await bridge.run('status', 'new', {}))['ecrReady'], true);
    expect(register.opened, hasLength(2));
    bridge.configurationOpen = true;
    await Future<void>.delayed(Duration.zero);
    expect(register.closed, [1, 2]);
  });

  test(
    'a different FP21 and idle expiry each require a new connection',
    () async {
      final link = Fp21BluetoothLink(
        idleTimeout: const Duration(milliseconds: 40),
      );
      addTearDown(link.release);
      final original = FiscalDevice.fromSettings(settings, checkoutLink: link);
      const other = 'AA:BB:CC:DD:EE:01';
      final second = FiscalDevice.fromSettings({
        ...settings,
        'deviceId': other,
      }, checkoutLink: link);
      await original.readStatus();
      await second.readStatus();
      expect(register.opened, [settings['deviceId'], other]);
      expect(register.closed, [1]);
      await Future<void>.delayed(const Duration(milliseconds: 75));
      expect(register.closed, [1, 2]);
      await second.readStatus();
      expect(register.opened, [settings['deviceId'], other, other]);
    },
  );

  test('releasing a busy link waits for its single owner to finish', () async {
    final link = Fp21BluetoothLink();
    final connection = FiscalDevice.fromSettings(settings).connection;
    final entered = Completer<void>();
    final resume = Completer<void>();
    final first = link.run(connection, (driver) async {
      entered.complete();
      await resume.future;
      return driver.readStatus();
    });
    await entered.future;
    await expectLater(
      link.run(connection, (driver) => driver.readStatus()),
      throwsStateError,
    );
    await link.release();
    expect(register.closed, isEmpty);
    resume.complete();
    expect((await first).ready, isTrue);
    expect(register.closed, [1]);
  });
}
