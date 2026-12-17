import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:chimera_companion/hardware/contracts.dart';
import 'package:chimera_companion/hardware/connection.dart';
import 'package:chimera_companion/hardware/fiscal_device.dart';
import 'package:chimera_companion/hardware/tcp_transport.dart';
import 'package:chimera_companion/hardware/tremol_adapter.dart';
import 'package:chimera_companion/hardware/tremol_protocol.dart';
import 'package:chimera_companion/hardware/datecs_gateway_adapter.dart';
import 'package:chimera_companion/hardware/datecs_gateway_protocol.dart';

class TremolPeer implements ByteSession {
  final List<int> commands = [];
  int? loseOn;
  int? reject03On;
  final statusBytes = [0, 0, 0, 0x30, 0, 0, 0];
  String subtotal = '20.00';
  String operatorName = 'Test operator';
  bool closed = false;
  int busyReplies = 0;
  int polls = 0;
  bool needsPassword = false;
  int passwordReplies = 0;
  final List<List<int>> requests = [];
  @override
  Future<List<int>> exchange(
    List<int> request,
    int? Function(List<int>) frameLength,
  ) async {
    requests.add(request);
    if (request.length > 1 && request.first != 2) {
      expect(request, [...ascii.encode('test-lan'), 10, 9]);
      needsPassword = false;
      passwordReplies++;
      return [0x40];
    }
    if (request.length == 1 && request.single == 9) {
      polls++;
      if (needsPassword) return [0x50];
      if (busyReplies > 0) {
        busyReplies--;
        return [0x41];
      }
      return [0x40];
    }
    final command = request[3];
    final sequence = request[2];
    commands.add(command);
    if (command == reject03On) {
      final body = [sequence, 0x30, 0x33];
      final sum = body.fold<int>(0, (a, b) => a ^ b);
      return [6, ...body, 0x30 + (sum >> 4), 0x30 + (sum & 15), 10];
    }
    if (command == loseOn) throw StateError('Socket disconnected after write');
    if (command == 0x4a) {
      operatorName = latin1
          .decode(request.sublist(4, request.length - 3))
          .split(';')[1]
          .trim();
    }
    final data = switch (command) {
      0x20 => statusBytes,
      0x33 => ascii.encode(subtotal),
      0x71 => ascii.encode('0001;0000001'),
      0x6a => ascii.encode('1;${operatorName.padRight(20)};1234;'),
      0x62 => ascii.encode('21.00%;11.00%;11.00%;00.00%;00.00%;00.00%;'),
      _ => null,
    };
    if (data != null) return TremolProtocol.encode(sequence, command, data);
    final body = [sequence, 0x30, 0x30];
    final sum = body.fold<int>(0, (a, b) => a ^ b);
    return [6, ...body, 0x30 + (sum >> 4), 0x30 + (sum & 15), 10];
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

FiscalConnection connection({
  String tcpPassword = '',
  String? loyaltyCode,
  FiscalModel model = FiscalModel.tremolM20,
}) => FiscalConnection(
  id: 'ecr',
  model: model,
  endpoint: LanEndpoint(host: '192.168.1.20', port: 9100),
  operatorNumber: 1,
  operatorPassword: '1234',
  cashPaymentCode: '0',
  cardPaymentCode: '1',
  loyaltyPaymentCode: loyaltyCode,
  tcpPassword: tcpPassword,
);
FiscalReceipt receipt({String name = 'Cafea',String? cui}) => FiscalReceipt(
  commandId: 'cmd',
  currency: 'RON',
  paymentMethod: FiscalPaymentMethod.cash,
  totalMinor: 2000,
  cui:cui,
  lines: [
    FiscalLine(
      name: name,
      quantityDecimal: '1',
      grossTotalMinor: 2000,
      unitPriceMinor: 2000,
      vatGroup: 'A',
    ),
  ],
);

FiscalConnection vatConnection(FiscalModel model) => connection(model: model);

class VatFixture extends FiscalDevice {
  VatFixture({FiscalModel model = FiscalModel.tremolFp21})
      : super(vatConnection(model));
  Map<String, double> rates = {'A': 0, 'B': 0, 'C': 0, 'D': 0, 'E': 0};
  Map<String, Object?> owner = {'registered': false, 'number': '12345678'};
  String? department = 'B';
  final reads = <String>[];
  @override
  Future<Map<String, double>> readVatRates() async {
    reads.add('rates');
    return rates;
  }
  @override
  Future<Map<String, Object?>> readSettings(String settingId, Map<String, dynamic> selector) async {
    reads.add(settingId);
    if (settingId == 'ownerVat') return owner;
    if (settingId == 'department' && selector['number'] == 1) return {'vatClass': department};
    throw StateError('Unexpected read');
  }
}

class DatecsPeer implements ByteSession {
  final List<List<int>> requests = [];
  @override
  Future<List<int>> exchange(
    List<int> request,
    int? Function(List<int>) frameLength,
  ) async {
    requests.add(request);
    final data = [
      request[5],
      ...request.sublist(6, 10),
      ...ascii.encode('0\t'),
      4,
      ...List.filled(8, 0x80),
      5,
    ];
    final body = [
      ...DatecsGatewayProtocol.nibbles(data.length + 4 + 32),
      ...data,
    ];
    return [
      1,
      ...body,
      ...DatecsGatewayProtocol.nibbles(body.fold<int>(0, (a, b) => a + b)),
      3,
    ];
  }

  @override
  Future<void> close() async {}
}

void main() {
  test('strict FP21 zero rate resolves only from the programmed nonpayer department', () async {
    final device = VatFixture();
    expect(await device.receiptVatGroups({0}, requireUniqueVat: true), {0:'B'});
    expect(device.reads, ['rates', 'ownerVat', 'department']);
    for (final invalid in [
      VatFixture()..owner = {'registered':true,'number':'12345678'},
      VatFixture()..owner = {'registered':false,'number':''},
      VatFixture()..owner = {'number':'12345678'},
      VatFixture()..department = 'E',
      VatFixture()..department = null,
      VatFixture()..rates['D'] = 21,
      VatFixture()..rates.remove('A'),
      VatFixture(model:FiscalModel.tremolM20),
      VatFixture(model:FiscalModel.datecsDp25),
    ]) {
      await expectLater(invalid.receiptVatGroups({0}, requireUniqueVat: true), throwsArgumentError);
    }
    final ordinary = VatFixture()..rates = {'A': 21, 'B': 11, 'C': 11, 'D': 0, 'E': 0};
    expect(await ordinary.receiptVatGroups({21}, requireUniqueVat: true), {21:'A'});
    await expectLater(ordinary.receiptVatGroups({11}, requireUniqueVat: true), throwsArgumentError);
    await expectLater(ordinary.receiptVatGroups({19}, requireUniqueVat: true), throwsArgumentError);
    expect(await ordinary.receiptVatGroups({11}, requireUniqueVat: false), {11:'B'});
    expect(ordinary.reads, everyElement('rates'));
  });
  test('FP21 prints the two exact tenders on one receipt, with a single close', () async {
    final peer = TremolPeer();
    final adapter = TremolAdapter(connection(model: FiscalModel.tremolFp21), sessions: (_) async => peer);
    final mixed = FiscalReceipt(
      commandId: 'mixed', currency: 'RON', paymentMethod: FiscalPaymentMethod.card,
      confirmedPaymentReference: 'test-payment', totalMinor: 2000, lines: receipt().lines,
      payments: [
        ReceiptPayment(method: FiscalPaymentMethod.card, amountMinor: 1245),
        ReceiptPayment(method: FiscalPaymentMethod.cash, amountMinor: 755),
      ],
    );
    final result = await adapter.printReceipt(mixed);
    expect(result.outcome, CommandOutcome.succeeded);
    expect(peer.requests.where((r) => r.length > 3 && r[3] == 0x35)
      .map((r) => ascii.decode(r.sublist(4, r.length - 3))).toList(), ['1;0;12.45;1','0;0;7.55;1']);
    expect(peer.commands.where((command) => command == 0x38).length, 1);
    expect(peer.commands.where((command) => command == 0x2a), hasLength(1));
    expect(peer.commands.last, 0x2a);
  });
  test('FP21 validates all three configured tenders before one close and drawer pulse', () async {
    final peer = TremolPeer();
    final register = connection(model: FiscalModel.tremolFp21, loyaltyCode: '2');
    final mixed = FiscalReceipt(
      commandId: 'mixed-loyalty', currency: 'RON', paymentMethod: FiscalPaymentMethod.card,
      confirmedPaymentReference: 'test-payment', totalMinor: 2000, lines: receipt().lines,
      payments: [
        ReceiptPayment(method: FiscalPaymentMethod.card, amountMinor: 1045),
        ReceiptPayment(method: FiscalPaymentMethod.cash, amountMinor: 755),
        ReceiptPayment(method: FiscalPaymentMethod.loyalty, amountMinor: 200),
      ],
    );
    final unconfigured = FiscalDevice(connection(model: FiscalModel.tremolFp21));
    expect(unconfigured.capabilities, isNot(contains('cashCardLoyalty')));
    expect(() => unconfigured.validateReceipt(mixed), throwsArgumentError);
    final device = FiscalDevice(register);
    expect(device.capabilities, contains('cashCardLoyalty'));
    device.validateReceipt(mixed);
    final adapter = TremolAdapter(register, sessions: (_) async => peer);
    expect((await adapter.printReceipt(mixed)).outcome, CommandOutcome.succeeded);
    expect(peer.requests.where((r) => r.length > 3 && r[3] == 0x35)
      .map((r) => ascii.decode(r.sublist(4, r.length - 3))).toList(),
      ['1;0;10.45;1', '0;0;7.55;1', '2;0;2.00;1']);
    expect(peer.commands.where((command) => command == 0x38), hasLength(1));
    expect(peer.commands.where((command) => command == 0x2a), hasLength(1));
  });
  TremolAdapter fp21(TremolPeer peer) => TremolAdapter(
    connection(model: FiscalModel.tremolFp21), sessions: (_) async => peer,
  );
  test('FP21 cash pulses once after identity, never on a card or automatic drawer', () async {
    final peer = TremolPeer();
    expect((await fp21(peer).printReceipt(receipt())).outcome, CommandOutcome.succeeded);
    expect(peer.commands, [0x20, 0x30, 0x31, 0x33, 0x35, 0x38, 0x71, 0x2a]);
    final auto = TremolPeer()..statusBytes[4] = 0x90;
    await fp21(auto).printReceipt(receipt());
    expect(auto.commands, isNot(contains(0x2a)));
    final card = TremolPeer();
    final paid = await fp21(card).printReceipt(FiscalReceipt(
      commandId: 'card', currency: 'RON', paymentMethod: FiscalPaymentMethod.card,
      confirmedPaymentReference: 'test-card', totalMinor: 2000, lines: receipt().lines,
    ));
    expect(paid.outcome, CommandOutcome.succeeded);
    expect(card.commands, isNot(contains(0x2a)));
    for (final lost in [0x35, 0x38, 0x71]) {
      final failed = TremolPeer()..loseOn = lost;
      expect((await fp21(failed).printReceipt(receipt())).outcome, CommandOutcome.unknown);
      expect(failed.commands, isNot(contains(0x2a)));
    }
  });
  test('FP21 drawer refusal or loss cannot replay a closed receipt', () async {
    for (final peer in [TremolPeer()..loseOn = 0x2a, TremolPeer()..reject03On = 0x2a]) {
      final sale = await fp21(peer).printReceipt(receipt());
      expect(sale.outcome, CommandOutcome.succeeded);
      expect(sale.reference, '0000001:0001');
      expect(sale.message, contains('sertar'));
      expect(peer.commands.where((c) => c == 0x2a), hasLength(1));
      expect(peer.commands.where((c) => c == 0x38), hasLength(1));
    }
  });
  test('FP21 deposit and withdrawal pulse only after ACK and preserve cash result', () async {
    for (final withdrawal in [true, false]) {
      final request = CashMovementRequest(commandId:'cash', amountMinor:500, withdrawal:withdrawal, reason:'Test');
      for (final lost in [null, 0x3b, 0x2a]) {
        final peer = TremolPeer()..loseOn = lost;
        final cash = await fp21(peer).cashMovement(request);
        expect(cash.outcome, lost == 0x3b ? CommandOutcome.unknown : CommandOutcome.succeeded);
        expect(peer.commands, [0x20, 0x3b, if (lost != 0x3b) 0x2a]);
        if (lost == 0x2a) expect(cash.message, contains('sertar'));
      }
      final auto = TremolPeer()..statusBytes[4] = 0x10;
      await fp21(auto).cashMovement(request);
      expect(auto.commands, [0x20, 0x3b]);
    }
  });
  test('RO cash deposit and withdrawal use signed amounts and the operator password',() async {
    for(final withdrawal in [false,true]) {
      final peer=TremolPeer();
      final result=await TremolAdapter(connection(),sessions:(_)async=>peer).cashMovement(CashMovementRequest(commandId:'cash-1',amountMinor:500,withdrawal:withdrawal,reason:'Fond initial'));
      expect(result.outcome,CommandOutcome.succeeded);
      final request=peer.requests.firstWhere((r)=>r.length>3&&r[3]==0x3b);
      expect(ascii.decode(request.sublist(4,request.length-3)),'1;1234;0;${withdrawal?'-':''}5.00@Fond initial');
      expect(peer.commands.where((c)=>c==0x3b),hasLength(1));
    }
  });
  test('cash timeout is unknown and never retries the command',() async {
    final peer=TremolPeer()..loseOn=0x3b;
    final result=await TremolAdapter(connection(),sessions:(_)async=>peer).cashMovement(CashMovementRequest(commandId:'cash-1',amountMinor:500,withdrawal:false,reason:'Fond'));
    expect(result.outcome,CommandOutcome.unknown);expect(peer.commands.where((c)=>c==0x3b),hasLength(1));
  });
  test('buyer tax ID uses the RO special fiscal document field, not free text',() async {
    final peer=TremolPeer();
    await TremolAdapter(connection(),sessions:(_)async=>peer).printReceipt(receipt(cui:'RO14399840'));
    final open=peer.requests.firstWhere((r)=>r.length>3&&r[3]==0x30);
    final fields=ascii.decode(open.sublist(4,open.length-3)).split(';');
    expect(fields[4],'1');expect(fields[5],'RO14399840'.padRight(15));
    expect(peer.commands, isNot(contains(0x37)));
  });
  test('raw diagnostic sends one frame and returns actual response bytes', () async {
    final peer = TremolPeer();
    final result = await TremolAdapter(connection(), sessions: (_) async => peer).rawCommand(0x20, []);
    expect(result.outcome, CommandOutcome.succeeded);
    expect(result.message, startsWith('RX '));
    expect(peer.commands, [0x20]);
  });
  test('raw command timeout never resends', () async {
    final peer = TremolPeer()..loseOn = 0x7d;
    final result = await TremolAdapter(connection(), sessions: (_) async => peer).rawCommand(0x7d, ascii.encode('Z;0'));
    expect(result.outcome, CommandOutcome.unknown);
    expect(peer.commands, [0x7d]);
  });
  test(
    'RO operator reset targets all operators, never daily Z',
    () async {
      final peer = TremolPeer();
      final result = await TremolAdapter(
        connection(),
        sessions: (_) async => peer,
      ).resetConfiguredOperatorReport();
      expect(result.outcome, CommandOutcome.succeeded);
      final request = peer.requests.singleWhere(
        (r) => r.length > 3 && r[3] == 0x7d,
      );
      expect(ascii.decode(request.sublist(4, request.length - 3)), 'Z;0');
      expect(peer.commands, isNot(contains(0x7c)));
    },
  );

  test(
    'lost operator reset response remains unknown and is not resent',
    () async {
      final peer = TremolPeer()..loseOn = 0x7d;
      final result = await TremolAdapter(
        connection(),
        sessions: (_) async => peer,
      ).resetConfiguredOperatorReport();
      expect(result.outcome, CommandOutcome.unknown);
      expect(peer.commands.where((c) => c == 0x7d).length, 1);
      expect(peer.commands, isNot(contains(0x7c)));
    },
  );
  test(
    'Tremol reads real VAT groups without assuming rate-to-letter mappings',
    () async {
      final peer = TremolPeer();
      expect(
        await TremolAdapter(
          connection(),
          sessions: (_) async => peer,
        ).readVatRates(),
        {'A': 21.0, 'B': 11.0, 'C': 11.0, 'D': 0.0, 'E': 0.0},
      );
      expect(peer.commands, [0x62]);
    },
  );
  test('Tremol setup reads operator without fiscal writes', () async {
    final peer = TremolPeer();
    final operator = await TremolAdapter(
      connection(),
      sessions: (_) async => peer,
    ).readOperatorConfiguration();
    expect(operator, {'name': 'Test operator', 'password': '1234'});
    expect(peer.commands, [0x6a]);
    expect(peer.closed, isTrue);
  });
  test('a prior power interruption still blocks an FP21 fiscal receipt', () async {
    final peer = TremolPeer();
    peer.statusBytes.setAll(0, [0x82, 0x80, 0x80, 0xd0, 0xa1, 0x80, 0x80]);
    final adapter = TremolAdapter(
      connection(model: FiscalModel.tremolFp21),
      sessions: (_) async => peer,
    );
    expect((await adapter.readStatus()).ready, isFalse);
    expect((await adapter.printReceipt(receipt())).outcome, CommandOutcome.rejected);
    expect(peer.commands, [0x20, 0x20]);
  });
  test('status exposes fiscal register flags without printing', () async {
    final peer = TremolPeer()..statusBytes[1] = 0x28;
    final status = await TremolAdapter(connection(), sessions: (_) async => peer).readStatus();
    expect(status.details['dailyReportNonZero'], true);
    expect(status.details['operatorReportNonZero'], true);
    expect(status.details['articleReportNonZero'], false);
    expect(peer.commands, [0x20]);
  });
  test('03 identifies exact rejected programming command, not an operator report request', () async {
    final peer = TremolPeer()..reject03On = 0x4a;
    final result = await TremolAdapter(connection(), sessions: (_) async => peer).renameConfiguredOperator('admin');
    expect(result.reference, 'daily_report_not_zero');
    expect(result.message, contains('4Ah'));
    expect(peer.commands, [0x20, 0x6a, 0x4a]);
  });
  test(
    'operator login renames configured slot and verifies without receipt or Z',
    () async {
      final peer = TremolPeer();
      final adapter = TremolAdapter(connection(), sessions: (_) async => peer);
      final result = await adapter.renameConfiguredOperator('admin');
      expect(result.outcome, CommandOutcome.succeeded);
      expect(peer.operatorName, 'admin');
      expect(peer.commands, [0x20, 0x6a, 0x4a, 0x6a]);
    },
  );
  test(
    'operator login returns unknown after lost write response, never emits Z',
    () async {
      final peer = TremolPeer()..loseOn = 0x4a;
      final result = await TremolAdapter(
        connection(),
        sessions: (_) async => peer,
      ).renameConfiguredOperator('admin');
      expect(result.outcome, CommandOutcome.unknown);
      expect(peer.commands, [0x20, 0x6a, 0x4a]);
    },
  );
  test('Z dispatches the zeroing operation exactly once', () async {
    final peer = TremolPeer();
    final result = await TremolAdapter(
      connection(),
      sessions: (_) async => peer,
    ).printReport(closeDay: true);
    expect(result.outcome, CommandOutcome.succeeded);
    final requests = peer.requests
        .where((r) => r.length > 3 && r[3] == 0x7c)
        .toList();
    expect(requests, hasLength(1));
    expect(
      requests.single.sublist(4, requests.single.length - 3),
      ascii.encode('Z'),
    );
  });
  test('Tremol non-fiscal uses only non-fiscal document commands', () async {
    final peer = TremolPeer();
    final result = await TremolAdapter(
      connection(),
      sessions: (_) async => peer,
    ).printNonFiscal(['CHIMERA TEST']);
    expect(result.outcome, CommandOutcome.succeeded);
    expect(peer.commands, [0x20, 0x2e, 0x37, 0x2f]);
  });
  test(
    'X report is always non-zeroing and waits for printer readiness',
    () async {
      final peer = TremolPeer();
      final result = await TremolAdapter(
        connection(),
        sessions: (_) async => peer,
      ).printXReport();
      expect(result.outcome, CommandOutcome.succeeded);
      final request = peer.requests.singleWhere(
        (r) => r.length > 3 && r[3] == 0x7c,
      );
      expect(request.sublist(4, request.length - 3), ascii.encode('X'));
      expect(peer.requests.last, [9]);
      expect(peer.closed, true);
    },
  );
  test('Tremol authenticates LAN separately from fiscal operator', () async {
    final peer = TremolPeer()..needsPassword = true;
    final result = await TremolAdapter(
      connection(tcpPassword: 'test-lan'),
      sessions: (_) async => peer,
    ).printReceipt(receipt());
    expect(result.outcome, CommandOutcome.succeeded);
    expect(peer.passwordReplies, 1);
  });
  test('Tremol missing LAN password never dispatches a receipt', () async {
    final peer = TremolPeer()..needsPassword = true;
    final result = await TremolAdapter(
      connection(),
      sessions: (_) async => peer,
    ).printReceipt(receipt());
    expect(result.outcome, CommandOutcome.rejected);
    expect(peer.commands, isEmpty);
  });
  test('Tremol pads the sale name to the vendor 36-byte field', () {
    final line = TremolAdapter(connection()).prepareLines(receipt()).single;
    expect(line.notes, isEmpty);
    final data = line.sale;
    expect(ascii.decode(data), '${'Cafea'.padRight(36)};A;20.00*1');
  });
  test('Tremol polls busy without resending fiscal commands', () async {
    final peer = TremolPeer()..busyReplies = 2;
    final result = await TremolAdapter(
      connection(),
      sessions: (_) async => peer,
    ).printReceipt(receipt());
    expect(result.outcome, CommandOutcome.succeeded);
    expect(peer.polls, 9);
    expect(peer.commands.where((c) => c == 0x31).length, 1);
  });
  test(
    'Tremol completes real command sequence, including subtotal validation',
    () async {
      final peer = TremolPeer();
      final result = await TremolAdapter(
        connection(),
        sessions: (_) async => peer,
      ).printReceipt(receipt());
      expect(result.outcome, CommandOutcome.succeeded);
      expect(peer.commands, [0x20, 0x30, 0x31, 0x33, 0x35, 0x38, 0x71]);
      expect(peer.closed, true);
    },
  );
  test('changed ECR subtotal prevents payment and receipt closure', () async {
    final peer = TremolPeer()..subtotal = '20.01';
    final result = await TremolAdapter(
      connection(),
      sessions: (_) async => peer,
    ).printReceipt(receipt());
    expect(result.outcome, CommandOutcome.unknown);
    expect(peer.commands, [0x20, 0x30, 0x31, 0x33]);
  });
  test('lost closure response is unknown and never retransmitted', () async {
    final peer = TremolPeer()..loseOn = 0x38;
    final result = await TremolAdapter(
      connection(),
      sessions: (_) async => peer,
    ).printReceipt(receipt());
    expect(result.outcome, CommandOutcome.unknown);
    expect(peer.commands.where((cmd) => cmd == 0x38).length, 1);
  });
  test('unsupported text is rejected before socket connection', () async {
    var connections = 0;
    final adapter = TremolAdapter(
      connection(),
      sessions: (_) async {
        connections++;
        return TremolPeer();
      },
    );
    await expectLater(
      adapter.printReceipt(receipt(name: 'Cafea;injection')),
      throwsArgumentError,
    );
    expect(connections, 0);
  });
  test(
    'Datecs retains gateway non-fiscal opening/text/closing bytes',
    () async {
      final peer = DatecsPeer();
      final result = await DatecsGatewayAdapter(
        connection().endpoint,
        sessions: (_) async => peer,
      ).printNonFiscal(['HELLO WORLD']);
      expect(result.outcome, CommandOutcome.succeeded);
      expect(peer.requests, [
        DatecsGatewayProtocol.encode(38, '', sequence: peer.requests[0][5]),
        DatecsGatewayProtocol.encode(
          42,
          'HELLO WORLD\t\t\t\t\t\t',
          sequence: peer.requests[1][5],
        ),
        DatecsGatewayProtocol.encode(39, '', sequence: peer.requests[2][5]),
      ]);
    },
  );
}
