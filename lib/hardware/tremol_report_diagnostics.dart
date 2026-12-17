import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'tremol_protocol.dart';

/// Only the three operator report reads enter this zone. It never logs payloads.
class TremolReportTrace {
  TremolReportTrace(this.operation);
  final String operation;
  int? command;
  static final _key = Object();
  static TremolReportTrace? get current =>
      Zone.current[_key] as TremolReportTrace?;

  static Future<T> run<T>(String operation, Future<T> Function() read) async {
    final trace = TremolReportTrace(operation);
    try {
      return await runZoned(read, zoneValues: {_key: trace});
    } catch (error) {
      final failure = TremolReportFailure.classify(error);
      trace.log('failure=${failure.code}');
      throw failure;
    }
  }

  void log(String metadata) {
    final cmd = command?.toRadixString(16).padLeft(2, '0') ?? '-';
    debugPrint('[TremolReport] op=$operation cmd=$cmd $metadata');
  }

  // Report character classes only: never emit fiscal values or digit counts.
  void fieldKind(String field, String value) {
    final kinds = <String>{};
    for (final byte in value.codeUnits) {
      kinds.add(switch (byte) {
        >= 48 && <= 57 => 'digits',
        32 => 'space',
        43 || 45 => 'sign',
        46 => 'dot',
        44 => 'comma',
        40 || 41 => 'parentheses',
        59 => 'separator',
        47 => 'slash',
        _ => 'other',
      });
    }
    log('invalidField=$field classes=${kinds.join(",")}');
  }

  static String _shortPayloadClass(int byte) => switch (byte) {
    0x40 => 'at',
    13 => 'cr',
    10 => 'lf',
    0 => 'nul',
    32 => 'space',
    2 => 'stx',
    3 => 'etx',
    4 => 'eot',
    6 => 'ack',
    0x0e => 'retry',
    0x15 => 'nak',
    0x1b => 'esc',
    0x3b => 'separator',
    >= 48 && <= 57 => 'digit',
    < 32 || 127 => 'control',
    _ => 'other',
  };
  void frame(List<int> bytes, int sequence, int expectedCommand) {
    if (bytes.isEmpty) {
      log('frame=empty');
      return;
    }
    final kind = bytes.first;
    final ack = kind == 6, data = kind == 2;
    final seqIndex = ack ? 1 : 2;
    final matched =
        (ack || data) && bytes.length > seqIndex && bytes[seqIndex] == sequence;
    final echo = data && bytes.length > 3 && bytes[3] == expectedCommand;
    log(
      'frame=${kind.toRadixString(16)} size=${bytes.length} sequenceMatch=$matched commandMatch=$echo lf=${bytes.last == 10}',
    );
    if (expectedCommand == 0x7b &&
        data &&
        bytes.length == 9 &&
        bytes[1] == 0x25) {
      final classes = bytes.sublist(4, 6).map(_shortPayloadClass).join(',');
      log(
        'shortFrame cmdByte=${bytes[3].toRadixString(16).padLeft(2, "0")} '
        'sequenceMatch=$matched checksumValid=${TremolProtocol.hasValidChecksum(bytes)} '
        'payloadClasses=$classes lf=${bytes.last == 10}',
      );
    }
    if (data &&
        matched &&
        echo &&
        bytes.length >= 7 &&
        expectedCommand != 0x7b) {
      final payload = bytes.sublist(4, bytes.length - 3);
      final lengths = <int>[0];
      for (final byte in payload) {
        if (byte == 59) {
          lengths.add(0);
        } else {
          lengths[lengths.length - 1]++;
        }
      }
      log(
        'fieldLengths=${lengths.join(",")} trailingSeparator=${payload.isNotEmpty && payload.last == 59}',
      );
    }
  }
}

class TremolReportFailure extends FormatException {
  const TremolReportFailure(this.code, String text) : super(text);
  final String code;

  static TremolReportFailure classify(Object error) {
    if (error is TremolReportFailure) return error;
    if (error is TremolCommandNotExecuted) {
      return error.control == 0x0e
          ? busy
          : const TremolReportFailure(
              'tremol_report_nak',
              'Casa a respins formatul cererii de raport (NAK 15h).',
            );
    }
    if (error is TimeoutException ||
        (error is PlatformException && error.code == 'FISCAL_TIMEOUT') ||
        (error is PlatformException &&
            error.code == 'FISCAL_TRANSPORT' &&
            error.message == 'Casa nu a răspuns prin USB.')) {
      return const TremolReportFailure(
        'tremol_report_timeout',
        'Casa nu a terminat răspunsul în timpul disponibil.',
      );
    }
    if (error is PlatformException && error.code == 'FISCAL_PERMISSION') {
      return const TremolReportFailure(
        'tremol_report_permission',
        'Android nu permite accesul la casa fiscală.',
      );
    }
    if ((error is PlatformException &&
            error.message == 'Portul fiscal este ocupat.') ||
        (error is StateError && error.message == 'Dispozitiv ocupat')) {
      return busy;
    }
    if (error is SocketException ||
        error is PlatformException ||
        error is IOException ||
        error is StateError) {
      return const TremolReportFailure(
        'tremol_report_transport',
        'Conexiunea cu casa nu a putut fi deschisă sau s-a întrerupt în timpul citirii.',
      );
    }
    return const TremolReportFailure(
      'tremol_report_frame',
      'Răspunsul primit de la casă nu este un cadru valid pentru comanda trimisă.',
    );
  }

  static const notReady = TremolReportFailure(
    'tremol_report_not_ready',
    'Casa semnalează că nu este pregătită pentru citirea raportului. Verifică starea imprimantei.',
  );
  static const password = TremolReportFailure(
    'tremol_report_lan_password',
    'Casa solicită o parolă LAN validă.',
  );
  static const busy = TremolReportFailure(
    'tremol_report_busy',
    'Casa sau portul de comunicație este ocupat.',
  );
  static const shape = TremolReportFailure(
    'tremol_report_shape',
    'Casa a răspuns la comandă, dar structura datelor raportului nu a fost recunoscută.',
  );
  static TremolReportFailure refused(String code) => TremolReportFailure(
    'tremol_report_refused',
    'Casa a refuzat citirea raportului (cod ECR $code).',
  );
}
