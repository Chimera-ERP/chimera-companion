part of 'tremol_settings.dart';

const _servicePassword = _Field(
  'password',
  'Parolă de programare (6 caractere)',
  'Programming password (6 characters)',
  'password',
  maxLength: 6,
);
String _password(_Values values, [int length = 6]) {
  final p = values['password'] as String;
  if (p.length != length) {
    throw FormatException('Parola trebuie să aibă $length caractere.');
  }
  return p;
}

String _clockValue(String input) {
  final m = RegExp(
    r'^(\d\d)-(\d\d)-(\d{4}|\d{2}) (\d\d:\d\d)(:\d\d)?$',
  ).firstMatch(input);
  if (m == null) throw const FormatException('Răspuns de ceas invalid.');
  final year = m[3]!.length == 2 ? '20${m[3]}' : m[3]!;
  final iso = '$year-${m[2]}-${m[1]}T${m[4]}${m[5] ?? ':00'}';
  _localDate(iso);
  return iso;
}

/// The journal may retain the verified ACK code, never the programmed text.
final class TremolFooterRejection extends FormatException {
  const TremolFooterRejection._(super.message);

  factory TremolFooterRejection.device(String ack, {required bool writing}) {
    if (!RegExp(r'^[0-9A-F]{2}$').hasMatch(ack)) {
      throw const FormatException('Cod de răspuns incorect.');
    }
    return TremolFooterRejection._(
      writing
          ? 'Casa a refuzat subsolul ($ack).'
          : 'Casa a refuzat citirea subsolului ($ack).',
    );
  }
}

/// Only fixed reasons and verified ACK codes may reach the hardware journal.
final class TremolClockRejection extends FormatException {
  const TremolClockRejection._(super.message);

  factory TremolClockRejection.device(String ack, {required bool writing}) {
    if (!RegExp(r'^[0-9A-F]{2}$').hasMatch(ack)) {
      throw const FormatException('Cod de răspuns incorect.');
    }
    return TremolClockRejection._(
      writing
          ? 'Casa a refuzat reglarea ceasului ($ack).'
          : 'Casa a refuzat verificarea dinaintea reglării ceasului ($ack).',
    );
  }
}

/// §2.8.7 includes every fiscal memory entry, including programming after Z.
/// The device reports minute precision, so the first provably later time is
/// the beginning of the following minute.
void validateTremolClockChange(
  String value,
  List<int> counters, {
  FiscalModel? model,
}) {
  final next = _localDate(value);
  final DateTime entry;
  try {
    final fields = _parts(counters, 4, prefix: '5');
    final counts = fields.take(3).map((field) {
      // FP21 right-aligns numbers in five ASCII columns on 6Eh option 5.
      final padded = model == FiscalModel.tremolFp21 && field.length == 5;
      final digits = padded ? field.replaceFirst(RegExp(r'^ +'), '') : field;
      if (!RegExp(r'^[0-9]{1,5}$').hasMatch(digits)) {
        throw const FormatException();
      }
      return int.parse(digits);
    }).toList();
    if (counts[1] == 0) {
      if (counts[0] != 0) throw const FormatException();
      return;
    }
    if (!RegExp(r'^\d\d-\d\d-20\d\d \d\d:\d\d$').hasMatch(fields[3])) {
      throw const FormatException();
    }
    entry = _localDate(_clockValue(fields[3]));
  } on FormatException {
    throw const TremolClockRejection._(
      'Nu se poate verifica ultima înregistrare din memoria fiscală. Ora nu a fost trimisă.',
    );
  }
  if (next.isBefore(entry.add(const Duration(minutes: 1)))) {
    throw const TremolClockRejection._(
      'Alege o oră ulterioară ultimului minut înregistrat în memoria fiscală.',
    );
  }
}

List<_Setting> _printerSettings(FiscalModel model) {
  final fp = model == FiscalModel.tremolFp21;
  final width = fp ? 48 : 32;
  _Setting line(
    String id,
    String ro,
    String en,
    String option,
    int n, {
    int? lines,
    bool password = false,
    bool readable = true,
  }) {
    String prefix(_Values selector) =>
        lines == null ? option : '$option;${selector['line']}';
    return _Setting(
      id,
      'receipt',
      ro,
      en,
      [
        _Field('text', 'Text', 'Text', 'text', maxLength: n, allowEmpty: true),
        if (password) _servicePassword,
      ],
      selectors: [
        if (lines != null)
          _Field('line', 'Rând', 'Line', 'integer', min: 1, max: lines),
      ],
      read: readable ? (s, v) => _Packet.text(0x69, prefix(s)) : null,
      decode: readable
          ? (data, s) => {
              'text': _parts(data, 1, prefix: prefix(s)).single.trimRight(),
            }
          : null,
      write: (s, v) => _Packet.text(
        0x49,
        '${prefix(s)};${password ? '${_password(v)};' : ''}${(v['text'] as String).padRight(n)}',
      ),
    );
  }

  final printerFields = [
    const _Field(
      'posNumber',
      'Număr POS',
      'POS number',
      'integer',
      min: 0,
      max: 9999,
    ),
    const _Field('printLogo', 'Tipărește sigla', 'Print logo', 'boolean'),
    const _Field(
      'openDrawer',
      'Deschide sertarul',
      'Open cash drawer',
      'boolean',
    ),
    const _Field(
      'autoCut',
      'Taie automat hârtia',
      'Automatically cut paper',
      'boolean',
    ),
    const _Field(
      'manualDisplay',
      'Afișaj extern manual',
      'Manual external display',
      'boolean',
    ),
    const _Field('currency', 'Afișează valuta', 'Show currency', 'boolean'),
    if (fp)
      const _Field('usbHost', 'Mod gazdă USB', 'USB host mode', 'boolean'),
  ];
  const fiscalRo =
      'Modificarea se înregistrează în memoria fiscală. Este necesar ca raportul zilnic să fie zero.';
  const fiscalEn =
      'This change writes to fiscal memory. The daily report must be zero.';
  const paymentName = _Field(
    'name',
    'Denumire plată',
    'Payment name',
    'text',
    maxLength: 10,
  );
  return [
    _Setting(
      'vatRates',
      'fiscal',
      'Cote TVA',
      'VAT rates',
      [
        for (final group in ['A', 'B', 'C', 'D'])
          _Field(
            group,
            'Cota $group (%)',
            'Rate $group (%)',
            'decimal',
            min: 0,
            max: 99.99,
            maxLength: 5,
          ),
        _servicePassword,
      ],
      zeroDay: true,
      noticeRo: fiscalRo,
      noticeEn: fiscalEn,
      read: (s, v) => _Packet.text(0x62, ''),
      decode: (d, s) {
        final rates = _parts(d, 6);
        return {
          for (var i = 0; i < 4; i++)
            String.fromCharCode(65 + i): rates[i].trim().replaceFirst(
              RegExp(r'%$'),
              '',
            ),
        };
      },
      write: (s, v) {
        String rate(String key) {
          final parts = (v[key] as String).split('.');
          if (parts.length == 2 && parts.last.length > 2) {
            throw const FormatException('Sunt permise două zecimale.');
          }
          return '${parts.first.padLeft(2, '0')}.${(parts.length == 2 ? parts.last : '').padRight(2, '0')}';
        }

        return _Packet.text(
          0x42,
          [
            _password(v),
            for (final key in ['A', 'B', 'C', 'D']) rate(key),
            '00.00',
          ].join(';'),
        );
      },
    ),
    _Setting(
      'decimalPosition',
      'fiscal',
      'Poziția zecimalelor',
      'Decimal point position',
      [
        const _Field(
          'position',
          'Zecimale',
          'Decimal places',
          'select',
          options: ['0', '2'],
        ),
        _servicePassword,
      ],
      zeroDay: true,
      noticeRo: fiscalRo,
      noticeEn: fiscalEn,
      read: (s, v) => _Packet.text(0x63, ''),
      decode: (d, s) => {'position': _parts(d, 1).single},
      write: (s, v) => _Packet.text(0x43, '${_password(v)};${v['position']}'),
    ),
    _Setting(
      'clock',
      'fiscal',
      'Data și ora',
      'Date and time',
      [
        const _Field(
          'dateTime',
          'Data și ora locală',
          'Local date and time',
          'datetime',
        ),
      ],
      zeroDay: true,
      read: (s, v) => _Packet.text(0x68, ''),
      decode: (d, s) => {'dateTime': _clockValue(decodeFiscalText(d))},
      write: (s, v) {
        final t = _localDate(v['dateTime']);
        return _Packet.text(
          0x48,
          '${_digits(t.day, 2)}-${_digits(t.month, 2)}-${_digits(t.year % 100, 2)} ${_digits(t.hour, 2)}:${_digits(t.minute, 2)}:${_digits(t.second, 2)}',
        );
      },
    ),
    line('greeting', 'Salut pe afișaj', 'Display greeting', 'D', 20),
    line('header', 'Antet bon', 'Receipt header', 'H', width, lines: 8),
    line('footer', 'Subsol bon', 'Receipt footer', 'F', width, lines: 3),
    line('cifLabel', 'Etichetă CIF', 'Tax ID label', 'C', 8, password: true),
    line('stornoLabel', 'Denumire storno', 'Reversal label', 'S', width),
    line(
      'customerReceiptName',
      'Titlu document client',
      'Customer receipt title',
      'I',
      width,
      readable: false,
    ),
    _Setting(
      'ownerVat',
      'fiscal',
      'Înregistrare TVA titular',
      'Owner VAT registration',
      [
        const _Field(
          'number',
          'Cod de TVA',
          'VAT number',
          'text',
          maxLength: 15,
        ),
        const _Field(
          'registered',
          'Înregistrat în scopuri de TVA',
          'VAT registered',
          'boolean',
        ),
        _servicePassword,
      ],
      zeroDay: true,
      read: (s, v) => _Packet.text(0x69, 'V'),
      decode: (d, s) {
        final p = _parts(d, 2, prefix: 'V');
        return {'number': p[0].trim(), 'registered': _bit(p[1])};
      },
      write: (s, v) {
        if (!RegExp(r'^[A-Z0-9]{1,15}$').hasMatch(v['number'])) {
          throw const FormatException('Cod de TVA invalid.');
        }
        return _Packet.text(
          0x49,
          'V;${_password(v)};${(v['number'] as String).padRight(15)};${v['registered'] ? 1 : 0}',
        );
      },
    ),
    _Setting(
      'restoreHeader',
      'receipt',
      'Restaurează ultimul antet salvat',
      'Restore saved header',
      [],
      write: (s, v) => _Packet.text(0x57, '0'),
    ),
    _Setting(
      'printHeader',
      'receipt',
      'Tipărește antetul pentru verificare',
      'Print header for review',
      [],
      write: (s, v) => _Packet.text(0x57, '1'),
    ),
    _Setting(
      'storeHeader',
      'receipt',
      'Salvează antetul în memoria fiscală',
      'Store header in fiscal memory',
      [_servicePassword],
      zeroDay: true,
      noticeRo: fiscalRo,
      noticeEn: fiscalEn,
      write: (s, v) => _Packet.text(0x57, '2;${_password(v)}'),
    ),
    _Setting(
      'operator',
      'operators',
      'Operator fiscal',
      'Fiscal operator',
      [
        const _Field('name', 'Nume', 'Name', 'text', maxLength: 20),
        const _Field(
          'password',
          'Parolă operator (4 caractere)',
          'Operator password (4 characters)',
          'password',
          maxLength: 4,
        ),
      ],
      selectors: [
        const _Field(
          'number',
          'Număr operator',
          'Operator number',
          'integer',
          min: 1,
          max: 20,
        ),
      ],
      read: (s, v) => _Packet.text(0x6a, s['number'].toString()),
      decode: (bytes, s) {
        final first = bytes.indexOf(59);
        final second = bytes.indexOf(59, first + 1);
        // Inspect only the length of the opaque four-byte password suffix.
        // Firmware may append one optional field terminator.
        final suffix = bytes.length - second - 1;
        if (first < 1 ||
            first > 2 ||
            second <= first ||
            second - first - 1 > 20 ||
            (suffix != 4 && !(suffix == 5 && bytes.last == 59)) ||
            int.tryParse(decodeFiscalText(bytes.sublist(0, first))) !=
                s['number']) {
          throw const FormatException('Răspuns de operator invalid.');
        }
        return {
          'name': decodeFiscalText(
            bytes.sublist(first + 1, second),
          ).trimRight(),
        };
      },
      zeroOperators: true,
      noticeRo:
          'Dacă acesta este operatorul configurat în Companion, actualizează și parola lui în setările locale.',
      noticeEn:
          'If Companion uses this operator, update the operator password in its local settings as well.',
      write: (s, v) => _Packet.text(
        0x4a,
        "${s['number']};${(v['name'] as String).padRight(20)};${_password(v, 4)}",
      ),
    ),
    for (final currency in [false, true])
      _Setting(
        currency ? 'currencyPayment' : 'payment',
        'payments',
        currency ? 'Plată în valută (9)' : 'Denumire tip de plată',
        currency ? 'Currency payment (9)' : 'Payment type name',
        [
          paymentName,
          if (currency)
            const _Field(
              'rate',
              'Curs valutar',
              'Exchange rate',
              'decimal',
              min: 0,
              max: 420,
              maxLength: 10,
            ),
        ],
        selectors: [
          if (!currency)
            const _Field(
              'number',
              'Număr plată',
              'Payment number',
              'integer',
              min: 1,
              max: 8,
            ),
        ],
        read: (s, v) => _Packet.text(0x64, ''),
        decode: (d, s) {
          final p = _parts(d, 11);
          return {
            'name': p[currency ? 9 : s['number'] as int].trimRight(),
            if (currency) 'rate': p[10].trim(),
          };
        },
        write: (s, v) {
          final rate = currency ? (v['rate'] as String).split('.') : null;
          if (rate != null &&
              ((rate.length > 1 && rate[1].length > 5) ||
                  rate.first.length > 4)) {
            throw const FormatException('Curs valutar invalid.');
          }
          return _Packet.text(
            0x44,
            [
              currency ? '9' : s['number'],
              (v['name'] as String).padRight(10),
              if (rate != null)
                "${rate.first.padLeft(4, '0')}.${(rate.length == 2 ? rate[1] : '').padRight(5, '0')}",
            ].join(';'),
          );
        },
      ),
    _Setting(
      'printerParameters',
      'printer',
      'Parametri imprimantă',
      'Printer parameters',
      printerFields,
      noticeRo: fp ? 'Schimbarea modului USB oprește imprimanta.' : null,
      noticeEn: fp ? 'Changing USB host mode powers off the printer.' : null,
      read: (s, v) => _Packet.text(0x65, ''),
      decode: (d, s) {
        final p = decodeFiscalText(d).split(';');
        if ((p.length != 9 && (fp || p.length != 8)) ||
            p[5] != '0' ||
            p[7] != '1' ||
            (!fp && p.length == 9 && p[8] != '0')) {
          throw const FormatException('Format de parametri incompatibil.');
        }
        return {
          'posNumber': int.parse(p[0]),
          'printLogo': _bit(p[1]),
          'openDrawer': _bit(p[2]),
          'autoCut': _bit(p[3]),
          'manualDisplay': _bit(p[4]),
          'currency': _bit(p[6]),
          if (fp) 'usbHost': _bit(p[8]),
        };
      },
      write: (s, v) => _Packet.text(
        0x45,
        [
          _digits(v['posNumber'], 4),
          for (final key in [
            'printLogo',
            'openDrawer',
            'autoCut',
            'manualDisplay',
          ])
            v[key] ? 1 : 0,
          0,
          v['currency'] ? 1 : 0,
          1,
          if (fp) v['usbHost'] ? 1 : 0,
        ].join(';'),
      ),
    ),
    _Setting(
      'activeLogo',
      'receipt',
      'Siglă activă',
      'Active logo',
      [
        _Field(
          'slot',
          'Număr siglă',
          'Logo slot',
          'integer',
          min: 0,
          max: fp ? 9 : 1,
        ),
      ],
      write: (s, v) => _Packet.text(0x23, v['slot'].toString()),
    ),
    _Setting(
      'logo',
      'receipt',
      'Încarcă siglă',
      'Upload logo',
      [
        _Field(
          'bitmap',
          'Imagine BMP monocromă',
          'Monochrome BMP',
          'file',
          bitmapWidth: fp ? 576 : 384,
        ),
      ],
      selectors: [
        _Field(
          'slot',
          'Număr siglă',
          'Logo slot',
          'integer',
          min: 0,
          max: fp ? 9 : 1,
        ),
      ],
      write: (s, v) =>
          _Packet(0x4d, [48 + (s['slot'] as int), ...v['bitmap'] as Uint8List]),
      noticeRo:
          'Înlocuiește sigla din poziția aleasă. Selectează separat sigla activă.',
      noticeEn:
          'Replaces the logo in the selected slot. Select the active logo separately.',
    ),
    _externalDisplay(),
  ];
}

_Setting _externalDisplay() {
  const commands = ['firstLine', 'secondLine', 'clear', 'screensaver'];
  final names = [
    'Prima linie',
    'A doua linie',
    'Ștergere afișaj',
    'Economizor de ecran',
  ];
  final english = ['First line', 'Second line', 'Clear display', 'Screensaver'];
  List<int> hex(String value) {
    if (value.length.isOdd || !RegExp(r'^[a-fA-F0-9]*$').hasMatch(value)) {
      throw const FormatException(
        'Octeții trebuie introduși ca perechi hexazecimale.',
      );
    }
    return [
      for (var i = 0; i < value.length; i += 2)
        int.parse(value.substring(i, i + 2), radix: 16),
    ];
  }

  return _Setting(
    'externalDisplay',
    'printer',
    'Protocol afișaj extern',
    'External display protocol',
    [
      _servicePassword,
      for (var i = 0; i < commands.length; i++)
        _Field(
          commands[i],
          '${names[i]} (hex)',
          '${english[i]} (hex)',
          'text',
          maxLength: 16,
          allowEmpty: i == 3,
        ),
      const _Field(
        'codeTable',
        'Tabel de recodificare (64 octeți hex, opțional)',
        'Recoding table (64 hex bytes, optional)',
        'text',
        maxLength: 128,
        required: false,
        allowEmpty: true,
      ),
    ],
    write: (s, v) {
      final data = encodeFiscalText(_password(v), maxBytes: 6).toList();
      for (final key in commands) {
        final bytes = hex(v[key]);
        data.addAll([
          bytes.length,
          ...bytes,
          ...List.filled(8 - bytes.length, 0),
        ]);
      }
      final table = hex(v['codeTable'] ?? '');
      if (table.isNotEmpty && table.length != 64) {
        throw const FormatException('Tabelul necesită exact 64 de octeți.');
      }
      return _Packet(0x46, [...data, if (table.isEmpty) 0 else 1, ...table]);
    },
  );
}
