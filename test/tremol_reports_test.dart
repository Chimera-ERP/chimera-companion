import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:chimera_companion/hardware/tremol_report_diagnostics.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:chimera_companion/hardware/connection.dart';
import 'package:chimera_companion/hardware/fiscal_device.dart';
import 'package:chimera_companion/hardware/tremol_adapter.dart';
import 'package:chimera_companion/hardware/tremol_protocol.dart';
import 'adapters_test.dart' as fixture;

class ReportPeer extends fixture.TremolPeer {
  String lastZ = '29-02-2024;0017;3', freeRecords = '0000;';
  String balances = '0;0;-0.05;2.01;10;20;0;22;0;+1.3;90.09';
  List<List<int>> lines = [
    ascii.encode('   RAPORT @  1'),
    [0x80, 32, 49],
  ];
  bool badChecksum = false, truncated = false, refused = false;
  List<int> Function(int)? tailFrame;
  final payloads = <String>[];
  @override
  Future<List<int>> exchange(
    List<int> request,
    int? Function(List<int>) frameLength,
  ) async {
    if (request.length == 1) return super.exchange(request, frameLength);
    final seq = request[2], cmd = request[3];
    commands.add(cmd);
    payloads.add(ascii.decode(request.sublist(4, request.length - 3)));
    if (cmd == 0x73 || cmd == 0x74) {
      return TremolProtocol.encode(
        seq,
        cmd,
        ascii.encode(cmd == 0x73 ? lastZ : freeRecords),
      );
    }
    if (cmd == 0x6e) {
      return TremolProtocol.encode(seq, cmd, ascii.encode(balances));
    }
    if (cmd != 0x7b) fail('Unexpected command');
    final ack = [seq, 0x30, refused ? 0x32 : 0x30];
    final sum = ack.reduce((a, b) => a ^ b);
    final reply = [
      6,
      ...ack,
      0x30 + (sum >> 4),
      0x30 + (sum & 15),
      10,
      for (final line in lines) ...TremolProtocol.encode(seq, cmd, line),
      ...?tailFrame?.call(seq),
      if (tailFrame == null) 0x40,
    ];
    if (badChecksum) reply[reply.length - 3] ^= 1;
    for (var i = 0; i < reply.length; i++) {
      final done = frameLength(reply.sublist(0, i));
      if (tailFrame == null) expect(done, isNull);
    }
    if (truncated) return reply.sublist(0, reply.length - 1);
    if (tailFrame == null) expect(frameLength(reply), reply.length);
    return reply;
  }
}

// Model a register retaining its last reply. RO §3.1 requires a fresh NBL.
class RetainingPeer extends fixture.TremolPeer {
  int? lastSequence;
  List<int> lastReply = [];
  @override
  Future<List<int>> exchange(
    List<int> request,
    int? Function(List<int>) length,
  ) async {
    if (request.first != 2) return super.exchange(request, length);
    if (request[2] == lastSequence) return lastReply;
    lastSequence = request[2];
    return lastReply = await super.exchange(request, length);
  }
}

class ClosingPeer extends ReportPeer {
  final closing = Completer<void>();
  final released = Completer<void>();
  @override
  Future<void> close() async {
    if (!closing.isCompleted) closing.complete();
    await released.future;
  }
}

void main() {
  late ReportPeer peer;
  late TremolAdapter adapter;
  setUp(() {
    peer = ReportPeer();
    adapter = TremolAdapter(
      FiscalConnection(
        id: 'test',
        model: FiscalModel.tremolFp21,
        endpoint: LanEndpoint(host: '127.0.0.1', port: 1234),
        operatorNumber: 1,
        operatorPassword: '1234',
        cashPaymentCode: '9',
        cardPaymentCode: '1',
      ),
      sessions: (_) async => peer,
    );
  });
  test(
    'successive LAN settings use independent replies after reconnect',
    () async {
      final device = RetainingPeer();
      TremolAdapter open() =>
          TremolAdapter(fixture.connection(), sessions: (_) async => device);
      await open().readStatus();
      expect(
        (await open().readSettings('operator', {'number': 1}))['name'],
        device.operatorName,
      );
      expect(device.commands, [0x20, 0x6a]);
    },
  );

  test(
    'a settings/report connection remains occupied until native close completes',
    () async {
      final device = ClosingPeer();
      var opens = 0;
      final hardware = TremolAdapter(
        fixture.connection(),
        sessions: (_) async {
          opens++;
          return device;
        },
      );
      final first = hardware.registerAmounts();
      await device.closing.future;
      final overlapping = expectLater(
        hardware.fiscalMemoryStatus(),
        throwsA(
          isA<TremolReportFailure>().having(
            (e) => e.code,
            'reason',
            'tremol_report_busy',
          ),
        ),
      );
      device.released.complete();
      await first;
      await overlapping;
      expect(opens, 1);
      expect((await hardware.fiscalMemoryStatus())['lastZNumber'], 17);
    },
  );

  test('vendor missing display and illegal command reply retains code A2', () {
    // ACK 21h, STE1=3Ah, STE2=32h, XOR=29h.
    expect(
      TremolProtocol.decode(
        [6, 0x21, 0x3a, 0x32, 0x32, 0x39, 10],
        sequence: 0x21,
        command: 0x6a,
      ).error,
      'A2',
    );
  });

  test('a valid checksum does not authenticate invalid ACK status digits', () {
    // XOR of 21h, 40h and 30h is 51h.
    expect(
      () => TremolProtocol.decode(
        [6, 0x21, 0x40, 0x30, 0x35, 0x31, 10],
        sequence: 0x21,
        command: 0x23,
      ),
      throwsFormatException,
    );
  });

  test(
    'operator failure codes distinguish transport, timeout and malformed fields without payloads',
    () async {
      final log = <String>[];
      final previous = debugPrint;
      debugPrint = (String? text, {int? wrapWidth}) {
        if (text != null) log.add(text);
      };
      addTearDown(() => debugPrint = previous);
      for (final pair in [
        (const SocketException('private endpoint'), 'transport'),
        (TimeoutException('private timeout'), 'timeout'),
      ]) {
        final hardware = TremolAdapter(
          fixture.connection(),
          sessions: (_) async => throw pair.$1,
        );
        await expectLater(
          hardware.registerAmounts(),
          throwsA(
            isA<TremolReportFailure>().having(
              (e) => e.code,
              'reason',
              'tremol_report_${pair.$2}',
            ),
          ),
        );
      }
      peer.balances = '0;private-sentinel;';
      await expectLater(
        adapter.registerAmounts(),
        throwsA(
          isA<TremolReportFailure>().having(
            (e) => e.code,
            'reason',
            'tremol_report_shape',
          ),
        ),
      );
      expect(
        log.join(' '),
        contains('fieldLengths=1,16,0 trailingSeparator=true'),
      );
      expect(log.join(' '), isNot(contains('private')));
    },
  );

  test(
    'last closed Z and remaining records require two valid read responses',
    () async {
      expect(await adapter.fiscalMemoryStatus(), {
        'lastZNumber': 17,
        'lastZDate': '2024-02-29',
        'freeZReportRecords': 0,
      });
      expect(peer.commands, [0x73, 0x74]);
      expect(peer.payloads, ['', '']);
      peer.freeRecords = '0123';
      expect((await adapter.fiscalMemoryStatus())['freeZReportRecords'], 123);
      for (final invalid in ['', '4', 'ABCD', '0123;extra']) {
        peer.freeRecords = invalid;
        await expectLater(adapter.fiscalMemoryStatus(), throwsFormatException);
      }
      peer.lastZ = '29-02-2025;0017;0';
      peer.commands.clear();
      await expectLater(adapter.fiscalMemoryStatus(), throwsFormatException);
      expect(peer.commands, [0x73]);
    },
  );
  test(
    'FP21 Bluetooth 6Eh accepts ten 13-byte amounts and one final separator',
    () async {
      final values = [
        '0.00',
        '-0.05',
        '91.45',
        '+2',
        '000001.50',
        '9999999999.99',
        '0',
        '0',
        '0',
        '12.34',
      ];
      String payload(List<String> slots) =>
          '0;${slots.map((v) => v.padLeft(13)).join(';')};';
      peer.balances = payload(values);
      expect((await adapter.registerAmounts())['amountsMinor'], [
        0,
        -5,
        9145,
        200,
        150,
        999999999999,
        0,
        0,
        0,
        1234,
      ]);
      for (final invalid in [
        '',
        '1.234',
        '2,99',
        '(1.00)',
        '1e3',
        '1 2.00',
        '12345678901234',
        '\t1.00',
      ]) {
        peer.balances = payload([invalid, ...values.skip(1)]);
        await expectLater(adapter.registerAmounts(), throwsFormatException);
      }
      peer.balances = '${payload(values)};';
      await expectLater(adapter.registerAmounts(), throwsFormatException);
    },
  );

  test(
    'FP21 Bluetooth 73h accepts a single field terminator before the 74h request',
    () async {
      peer.lastZ = '29-02-2024;0017;0003;';
      expect(await adapter.fiscalMemoryStatus(), {
        'lastZNumber': 17,
        'lastZDate': '2024-02-29',
        'freeZReportRecords': 0,
      });
      for (final invalid in [
        '29-02-2024;0017;0003;;',
        '29-02-2024;0017;;',
        '29-02-2024;0000;0003;',
      ]) {
        peer.commands.clear();
        peer.lastZ = invalid;
        await expectLater(adapter.fiscalMemoryStatus(), throwsFormatException);
        expect(peer.commands, [0x73]);
      }
    },
  );
  test('RO balances use 6Eh/0 and the configured tender slots', () async {
    final amounts = await adapter.registerAmounts();
    expect(amounts, {
      'currency': 'RON',
      'cashSlot': 9,
      'cardSlot': 1,
      'cashMinor': 9009,
      'cardMinor': -5,
      'amountsMinor': [0, -5, 201, 1000, 2000, 0, 2200, 0, 130, 9009],
    });
    expect(peer.commands, [0x6e]);
    expect(peer.payloads, ['0']);
    expect(peer.closed, isTrue);
  });
  test(
    'wrong option, malformed cents or missing slots reject the entire snapshot',
    () async {
      for (final value in [
        '1;0;0;0;0;0;0;0;0;0;0',
        '0;0;0;0;0;0;0;0;0;0',
        '0;bad;0;0;0;0;0;0;0;0;0',
        '0;0;0;0;0;0;0;0;0;0;0.009',
      ]) {
        peer.balances = value;
        await expectLater(adapter.registerAmounts(), throwsFormatException);
      }
    },
  );
  test(
    'brief report selects PC storage and preserves layout, embedded @ and CP1252',
    () async {
      expect(await adapter.fiscalMemorySummary('2024-02-29', '2026-03-01'), {
        'fromDate': '2024-02-29',
        'toDate': '2026-03-01',
        'reportText': '   RAPORT @  1\n€ 1',
      });
      expect(peer.commands, [0x7b]);
      expect(peer.payloads, ['290224;010326;8']);
      expect(peer.closed, isTrue);
    },
  );
  test(
    'invalid calendar dates, centuries and reversed ranges never contact the device',
    () async {
      for (final dates in [
        ('2025-02-29', '2025-03-01'),
        ('2100-01-01', '2100-02-01'),
        ('2026-01-01', '2025-12-31'),
        ('01-10-25', '2025-12-31'),
      ]) {
        await expectLater(
          adapter.fiscalMemorySummary(dates.$1, dates.$2),
          throwsFormatException,
        );
      }
      expect(peer.polls, 0);
      expect(peer.commands, isEmpty);
    },
  );
  test(
    'FP21 7Bh consumes the complete checked SDK end frame after all report lines',
    () async {
      List<int> ending(
        int seq, {
        int cmd = 0,
        int marker = 0x40,
        int reserved = 0,
      }) {
        final sum = 0x25 ^ seq ^ cmd ^ marker ^ reserved;
        return [
          2,
          0x25,
          seq,
          cmd,
          marker,
          reserved,
          0x30 + (sum >> 4),
          0x30 + (sum & 15),
          10,
        ];
      }

      for (final reserved in [0x00, 0x0a, 0x40, 0xff]) {
        peer.tailFrame = (seq) => ending(seq, reserved: reserved);
        final result = await adapter.fiscalMemorySummary(
          '2026-01-01',
          '2026-01-01',
        );
        expect(result['reportText'], '   RAPORT @  1\n€ 1');
      }
      for (final invalid in [
        'checksum',
        'truncated',
        'sequence',
        'command',
        'marker',
        'lf',
        'trailer',
      ]) {
        peer.tailFrame = (seq) {
          final frame = ending(
            invalid == 'sequence' ? seq ^ 1 : seq,
            cmd: invalid == 'command' ? 0x41 : 0,
            marker: invalid == 'marker' ? 0x41 : 0x40,
          );
          if (invalid == 'checksum') frame[7] ^= 1;
          if (invalid == 'lf') frame[8] = 13;
          if (invalid == 'truncated') frame.removeLast();
          if (invalid == 'trailer') frame.add(0x55);
          return frame;
        };
        await expectLater(
          adapter.fiscalMemorySummary('2026-01-01', '2026-01-01'),
          throwsFormatException,
        );
      }
    },
  );

  test(
    'unknown short 7Bh frames report only command and structural classes and never complete the report',
    () async {
      final log = <String>[];
      final previous = debugPrint;
      debugPrint = (String? s, {int? wrapWidth}) {
        if (s != null) log.add(s);
      };
      addTearDown(() => debugPrint = previous);
      for (final corrupt in [false, true]) {
        for (final entry in [
          (0x41, [0x40, 13], 'at,cr'),
          (0x55, [10, 0], 'lf,nul'),
          (0x56, [32, 55], 'space,digit'),
          (0x57, [88, 89], 'other,other'),
          (0x58, [6, 21], 'ack,nak'),
        ]) {
          log.clear();
          peer.tailFrame = (seq) {
            final frame = TremolProtocol.encode(seq, entry.$1, entry.$2);
            if (corrupt) frame[frame.length - 2] ^= 1;
            return frame;
          };
          await expectLater(
            adapter.fiscalMemorySummary('2026-01-01', '2026-01-01'),
            throwsFormatException,
          );
          final observed = log.where((m) => m.contains('shortFrame')).single;
          expect(observed, contains('cmdByte=${entry.$1.toRadixString(16)}'));
          expect(observed, contains('checksumValid=${!corrupt}'));
          expect(observed, contains('payloadClasses=${entry.$3}'));
          expect(observed, isNot(contains('XY')));
        }
      }
      peer.tailFrame = (seq) =>
          TremolProtocol.encode(seq, 0x55, [64, 13]).sublist(0, 8);
      await expectLater(
        adapter.fiscalMemorySummary('2026-01-01', '2026-01-01'),
        throwsFormatException,
      );
    },
  );

  test('reject corrupt, truncated, blank, and refused reports', () async {
    for (final issue in ['checksum', 'truncated', 'blank', 'refused']) {
      peer = ReportPeer()
        ..badChecksum = issue == 'checksum'
        ..truncated = issue == 'truncated'
        ..refused = issue == 'refused';
      if (issue == 'blank') peer.lines = [];
      await expectLater(
        adapter.fiscalMemorySummary('2026-01-01', '2026-01-01'),
        throwsFormatException,
      );
      expect(peer.commands, [0x7b]);
    }
  });
  test('prints the brief report for the inclusive dates once, independently of daily X/Z', () async {
    final paper = fixture.TremolPeer();
    final printer = TremolAdapter(fixture.connection(model: FiscalModel.tremolFp21), sessions: (_) async => paper);
    final result = await printer.printFiscalMemorySummary('2024-02-29', '2026-03-01');
    expect(result.outcome.name, 'succeeded');
    expect(paper.commands, [0x20, 0x7b]);
    final request = paper.requests.singleWhere((frame) => frame.length > 3 && frame[3] == 0x7b);
    expect(ascii.decode(request.sublist(4, request.length - 3)), '290224;010326');
    final invalid = await printer.printFiscalMemorySummary('2025-02-29', '2026-03-01');
    expect(invalid.outcome.name, 'rejected');
    expect(paper.commands, [0x20, 0x7b]);
    paper.loseOn = 0x7b;
    expect((await printer.printFiscalMemorySummary('2026-03-01', '2026-03-01')).outcome.name, 'unknown');
    expect(paper.commands, [0x20, 0x7b, 0x20, 0x7b]);
  });
  test(
    'report capabilities use a separate field and require a Romanian Tremol adapter',
    () {
      final fp = FiscalDevice(
        fixture.connection(model: FiscalModel.tremolFp21),
      );
      expect(fp.reportCapabilities, [
        'registerAmounts',
        'fiscalMemorySummary',
        'fiscalMemoryStatus',
        'fiscalMemorySummaryPrint',
      ]);
      expect(
        fp.capabilities.toSet().intersection(fp.reportCapabilities.toSet()),
        isEmpty,
      );
      final datecs = FiscalDevice(
        fixture.connection(model: FiscalModel.datecsDp25),
      );
      expect(datecs.reportCapabilities, isEmpty);
    },
  );
}
