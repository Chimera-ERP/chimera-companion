part of 'tremol_settings.dart';

// Romanian ZFPLab 2601151250, sections 2.4 and 2.5. Keep reply byte fields
// intact until decoded: a PLU's department is a binary offset, not text.
List<List<int>> _registerReply(List<int> data, int length) {
  final fields = <List<int>>[[]];
  for (final byte in data) {
    if (byte == 0x3b) {
      fields.add([]);
    } else {
      fields.last.add(byte);
    }
  }
  if (fields.length != length) {
    throw const FormatException('Unexpected register reply');
  }
  return fields;
}

String _rText(List<int> bytes) => decodeFiscalText(bytes).trimRight();

String _rFixed(Object? value, int width) {
  final text = value as String? ?? '';
  if (text.contains(';')) {
    throw const FormatException('Invalid register text');
  }
  encodeFiscalText(text, maxBytes: width);
  return text.padRight(width);
}

String _rNumber(Map<String, dynamic> selector, int width) =>
    (selector['number'] as int).toString().padLeft(width, '0');

String _rCategory(Object? value) {
  final text = value as String;
  if (!RegExp(r'^\d{1,4}(\.\d{1,2})?$').hasMatch(text)) {
    throw const FormatException('Invalid category');
  }
  return text;
}

String _rDigits(Object? value, int maxLength) {
  final text = value as String;
  if (text.length > maxLength || !RegExp(r'^\d+$').hasMatch(text)) {
    throw const FormatException('Numeric identifier required');
  }
  return text;
}

void _rCheckNumber(List<int> bytes, Map<String, dynamic> selector) {
  if (int.tryParse(_rText(bytes)) != selector['number']) {
    throw const FormatException('Different register entry');
  }
}

List<_Setting> _registerSettings(FiscalModel model) {
  final pluNumber = _Field(
    'number',
    'Număr articol PLU',
    'PLU number',
    'integer',
    min: 1,
    max: 99999,
  );
  final depNumber = _Field(
    'number',
    'Număr departament',
    'Department number',
    'integer',
    min: 1,
    max: 99,
  );
  final vat = _Field(
    'vatClass',
    'Grupă fiscală',
    'Tax group',
    'select',
    options: ['A', 'B', 'C', 'D', 'E', 'F'],
  );
  const priceOptions = {
    '0': ('Preț fix', 'Fixed price'),
    '1': ('Preț liber', 'Free price'),
    '2': ('Preț limitat', 'Limited price'),
    '4': ('Preț fix, tranzacție unică', 'Fixed price, single transaction'),
    '5': ('Preț liber, tranzacție unică', 'Free price, single transaction'),
    '6': (
      'Preț limitat, tranzacție unică',
      'Limited price, single transaction',
    ),
  };
  final price = _Field('price', 'Preț', 'Price', 'decimal', maxLength: 10);
  final priceMode = _Field(
    'priceMode',
    'Regim de preț',
    'Price mode',
    'select',
    options: ['0', '1', '2'],
    optionLabels: priceOptions,
  );
  final taxNumber = _Field(
    'taxNumber',
    'Cod altă taxă',
    'Other charge number',
    'text',
    maxLength: 11,
  );
  final taxAmount = _Field(
    'taxAmount',
    'Valoare altă taxă',
    'Other charge amount',
    'decimal',
    maxLength: 11,
  );
  final category = _Field(
    'category',
    'Cod categorie (####.##)',
    'Category code (####.##)',
    'text',
    maxLength: 7,
  );
  final serviceKey = _Field(
    'servicePassword',
    'Parolă service',
    'Service password',
    'password',
    maxLength: 6,
  );
  String checkedServiceKey(Map<String, dynamic> selector) {
    final key = selector['servicePassword'] as String;
    if (key.length != 6 || key.contains(';')) {
      throw const FormatException('Invalid service credential');
    }
    return key;
  }

  _Setting article(
    String id,
    String ro,
    String en,
    String option,
    List<_Field> fields,
    _Encode write,
    Map<String, Object?> Function(List<List<int>>) decodeValue,
    int count,
  ) => _Setting(
    id,
    'articles',
    ro,
    en,
    fields,
    selectors: [pluNumber],
    write: write,
    read: (s, v) => _Packet.text(0x6b, '${_rNumber(s, 5)};$option'),
    decode: (bytes, s) {
      final parts = _registerReply(bytes, count);
      _rCheckNumber(parts[0], s);
      if (_rText(parts[1]) != option) {
        throw const FormatException('Different PLU operation');
      }
      return decodeValue(parts);
    },
  );

  _Packet simpleArticle(
    Map<String, dynamic> s,
    String option,
    List<Object> values,
  ) => _Packet.text(0x4b, [_rNumber(s, 5), option, ...values].join(';'));

  String serviceDate(String iso) =>
      [iso.substring(8), iso.substring(5, 7), iso.substring(0, 4)].join('-');
  String readDate(List<int> bytes) {
    final match = RegExp(
      r'^(\d{2})-(\d{2})-(\d{4})$',
    ).firstMatch(_rText(bytes));
    if (match == null) {
      throw const FormatException('Invalid service expiry date');
    }
    final iso = '${match[3]}-${match[2]}-${match[1]}';
    final date = DateTime.tryParse(iso);
    if (date == null || !date.toIso8601String().startsWith(iso)) {
      throw const FormatException('Invalid service expiry date');
    }
    return iso;
  }

  _Setting serviceSetting(
    String id,
    String ro,
    String en,
    String option,
    List<_Field> fields,
    List<String> Function(Map<String, dynamic>) encodeFields,
    Map<String, Object?> Function(List<List<int>>) decodeFields,
  ) => _Setting(
    id,
    'service',
    ro,
    en,
    fields,
    selectors: [serviceKey],
    write: (s, v) => _Packet.text(
      0x53,
      ['L', 'P', checkedServiceKey(s), option, ...encodeFields(v)].join(';'),
    ),
    read: (s, v) =>
        _Packet.text(0x53, ['L', 'R', checkedServiceKey(s), option].join(';')),
    decode: (bytes, s) {
      final fieldsRaw = _registerReply(bytes, 4 + fields.length);
      if (_rText(fieldsRaw[0]) != 'L' ||
          _rText(fieldsRaw[1]) != 'R' ||
          _rText(fieldsRaw[3]) != option) {
        throw const FormatException('Different service setting');
      }
      // The printer echoes the password at index 2. It never leaves this decoder.
      return decodeFields(fieldsRaw.sublist(4));
    },
  );

  final customerTextFields = <String, int>{
    'vatNumber': 15,
    'name': 30,
    'address': 30,
    'line1': 20,
    'line2': 20,
    'line3': 20,
    'line4': 20,
  };
  return [
    _Setting(
      'department',
      'departments',
      'Departament',
      'Department',
      [
        _Field('name', 'Denumire', 'Name', 'text', maxLength: 20),
        vat,
        price,
        _Field(
          'priceMode',
          'Regim de preț',
          'Price mode',
          'select',
          options: ['0', '1', '2', '4', '5', '6'],
          optionLabels: priceOptions,
        ),
        category,
        _Field(
          'additionalName',
          'Continuarea denumirii',
          'Name continuation',
          'text',
          maxLength: 14,
          allowEmpty: true,
        ),
      ],
      selectors: [depNumber],
      noticeRo:
          'După schimbarea grupei fiscale, actualizează grupa articolelor atașate departamentului.',
      noticeEn:
          'When changing tax group, update the tax group for articles assigned to this department.',
      write: (s, v) => _Packet.text(
        0x47,
        [
          _rNumber(s, 2),
          _rFixed(v['name'], 20),
          v['vatClass'],
          v['price'],
          v['priceMode'],
          _rCategory(v['category']),
          _rFixed(v['additionalName'], 14),
        ].join(';'),
      ),
      read: (s, v) => _Packet.text(0x67, _rNumber(s, 2)),
      decode: (bytes, s) {
        final f = _registerReply(bytes, 10);
        _rCheckNumber(f[0], s);
        final name = decodeFiscalText(f[1]);
        return {
          'name': (name.length > 20 ? name.substring(0, 20) : name).trimRight(),
          'additionalName': name.length > 20
              ? name.substring(20).trimRight()
              : '',
          'vatClass': _rText(f[2]),
          'price': _rText(f[7]).trim(),
          'priceMode': _rText(f[8]),
          'category': _rText(f[9]).trim(),
        };
      },
    ),
    article(
      'pluGeneral',
      'Date articol PLU',
      'PLU article details',
      '1',
      [
        _Field(
          'name',
          'Denumire articol',
          'Article name',
          'text',
          maxLength: 34,
        ),
        price,
        priceMode,
        vat,
        _Field(
          'department',
          'Departament (0 fără departament)',
          'Department (0 unassigned)',
          'integer',
          min: 0,
          max: 19,
        ),
        taxNumber,
        taxAmount,
        _Field('single', 'Tranzacție unică', 'Single transaction', 'boolean'),
      ],
      (s, v) {
        final prefix = [
          _rNumber(s, 5),
          '1',
          _rFixed(v['name'], 34),
          v['price'],
          v['priceMode'],
          v['vatClass'],
          '',
        ].join(';');
        final suffix = [
          '',
          _rDigits(v['taxNumber'], 11),
          v['taxAmount'],
          v['single'] == true ? '1' : '0',
        ].join(';');
        return _Packet(0x4b, [
          ...encodeFiscalText(prefix, maxBytes: 100),
          0x80 + (v['department'] as int),
          ...encodeFiscalText(suffix, maxBytes: 32),
        ]);
      },
      (f) {
        if (f[6].length != 1 ||
            f[6].single < 0x80 ||
            f[6].single > 0x93 ||
            !['0', '1'].contains(_rText(f[13]))) {
          throw const FormatException('Invalid PLU settings');
        }
        return {
          'name': _rText(f[2]),
          'price': _rText(f[3]).trim(),
          'priceMode': _rText(f[4]),
          'vatClass': _rText(f[5]),
          'department': f[6].single - 0x80,
          'taxNumber': _rText(f[7]).trim(),
          'taxAmount': _rText(f[8]).trim(),
          'single': _rText(f[13]) == '1',
        };
      },
      15,
    ),
    article(
      'pluQuantity',
      'Stoc articol PLU',
      'PLU stock',
      '2',
      [
        _Field(
          'quantity',
          'Cantitate disponibilă',
          'Available quantity',
          'text',
          maxLength: 11,
        ),
        _Field(
          'mode',
          'Regim de stoc',
          'Stock mode',
          'select',
          options: ['0', '1', '2'],
          optionLabels: {
            '0': ('Fără urmărire', 'Unmonitored'),
            '1': ('Blochează stocul negativ', 'Block negative stock'),
            '2': ('Permite stoc negativ', 'Allow negative stock'),
          },
        ),
      ],
      (s, v) {
        final qty = v['quantity'] as String;
        if (!RegExp(r'^-?\d+(\.\d{1,3})?$').hasMatch(qty)) {
          throw const FormatException('Invalid stock quantity');
        }
        return simpleArticle(s, '2', [qty, v['mode']]);
      },
      (f) => {'quantity': _rText(f[2]).trim(), 'mode': _rText(f[3])},
      4,
    ),
    article(
      'pluBarcode',
      'Cod de bare articol PLU',
      'PLU barcode',
      '3',
      [
        _Field(
          'barcode',
          'Cod de bare (13 cifre)',
          'Barcode (13 digits)',
          'text',
          maxLength: 13,
        ),
      ],
      (s, v) {
        final code = _rDigits(v['barcode'], 13);
        if (code.length != 13) {
          throw const FormatException('13 digits required');
        }
        return simpleArticle(s, '3', [code]);
      },
      (f) => {'barcode': _rText(f[2])},
      3,
    ),
    article(
      'pluPrice',
      'Preț articol PLU',
      'PLU price',
      '4',
      [price, priceMode, taxNumber, taxAmount],
      (s, v) => simpleArticle(s, '4', [
        v['price'],
        v['priceMode'],
        _rDigits(v['taxNumber'], 11),
        v['taxAmount'],
      ]),
      (f) => {
        'price': _rText(f[2]).trim(),
        'priceMode': _rText(f[3]),
        'taxNumber': _rText(f[4]).trim(),
        'taxAmount': _rText(f[5]).trim(),
      },
      6,
    ),
    article(
      'pluCategory',
      'Categorie articol PLU',
      'PLU category',
      '5',
      [category],
      (s, v) => simpleArticle(s, '5', [_rCategory(v['category'])]),
      (f) => {'category': _rText(f[2]).trim()},
      3,
    ),
    _Setting(
      'customer',
      'customers',
      'Client pentru facturare',
      'Invoice customer',
      [
        _Field(
          'vatNumber',
          'Cod de înregistrare TVA',
          'VAT registration number',
          'text',
          maxLength: 15,
        ),
        _Field(
          'name',
          'Denumire client',
          'Customer name',
          'text',
          maxLength: 30,
        ),
        _Field('address', 'Adresă', 'Address', 'text', maxLength: 30),
        for (var i = 1; i <= 4; i++)
          _Field(
            'line$i',
            'Linie suplimentară $i',
            'Additional line $i',
            'text',
            maxLength: 20,
            allowEmpty: true,
          ),
      ],
      selectors: [
        _Field(
          'number',
          'Număr client',
          'Customer number',
          'integer',
          min: 1,
          max: 999,
        ),
      ],
      write: (s, v) => _Packet.text(
        0x52,
        [
          'P',
          _rNumber(s, 3),
          for (final e in customerTextFields.entries)
            _rFixed(v[e.key], e.value),
        ].join(';'),
      ),
      read: (s, v) => _Packet.text(0x52, 'R;${_rNumber(s, 3)}'),
      decode: (bytes, s) {
        final f = _registerReply(bytes, 10);
        if (_rText(f[0]) != 'R') {
          throw const FormatException('Invalid customer response');
        }
        _rCheckNumber(f[1], s);
        return {
          for (final (i, key) in customerTextFields.keys.indexed)
            key: _rText(f[i + 2]),
        };
      },
    ),
    _Setting(
      'otherChargeName',
      'taxes',
      'Denumire altă taxă',
      'Other charge name',
      [_Field('name', 'Denumire taxă', 'Charge name', 'text', maxLength: 12)],
      selectors: [
        _Field(
          'number',
          'Număr taxă',
          'Charge number',
          'integer',
          min: 1,
          max: 7,
        ),
      ],
      write: (s, v) =>
          _Packet.text(0x53, 'A;P;${s["number"]};${_rFixed(v["name"], 12)}'),
      read: (s, v) => _Packet.text(0x53, 'A;R;${s["number"]}'),
      decode: (bytes, s) {
        final f = _registerReply(bytes, 4);
        if (_rText(f[0]) != 'A' || _rText(f[1]) != 'R') {
          throw const FormatException('Invalid other charge response');
        }
        _rCheckNumber(f[2], s);
        return {'name': _rText(f[3])};
      },
    ),
    _Setting(
      'invoiceCopies',
      'receipt',
      'Număr copii factură',
      'Number of invoice copies',
      [
        _Field(
          'copies',
          'Copii (0–5)',
          'Copies (0–5)',
          'integer',
          min: 0,
          max: 5,
        ),
      ],
      write: (s, v) => _Packet.text(0x4f, 'D;W;${v["copies"]}'),
      read: (s, v) => _Packet.text(0x4f, 'D;R'),
      decode: (bytes, s) {
        final f = _registerReply(bytes, 3);
        final n = int.tryParse(_rText(f[2]));
        if (_rText(f[0]) != 'D' ||
            _rText(f[1]) != 'R' ||
            n == null ||
            n < 0 ||
            n > 5) {
          throw const FormatException('Invalid invoice copies response');
        }
        return {'copies': n};
      },
    ),
    serviceSetting(
      'serviceExpiry',
      'Expirarea contractului de service',
      'Service contract expiry',
      '1',
      [_Field('expiry', 'Data expirării', 'Expiry date', 'date')],
      (v) => [serviceDate(v['expiry'] as String)],
      (f) => {'expiry': readDate(f[0])},
    ),
    serviceSetting(
      'serviceMessages',
      'Mesajele contractului de service',
      'Service contract messages',
      '3',
      [
        for (var i = 1; i <= 3; i++)
          _Field(
            'line$i',
            'Mesaj $i',
            'Message $i',
            'text',
            maxLength: 48,
            allowEmpty: true,
          ),
      ],
      (v) => [for (var i = 1; i <= 3; i++) v['line$i'] as String? ?? ''],
      (f) => {for (var i = 0; i < 3; i++) 'line${i + 1}': _rText(f[i])},
    ),
    _Setting(
      'disableServiceContract',
      'service',
      'Dezactivare funcție contract de service',
      'Disable service contract function',
      [],
      selectors: [serviceKey],
      write: (s, v) => _Packet.text(0x53, 'L;P;${checkedServiceKey(s)};2'),
      noticeRo: 'Dezactivează funcția contractului de service în aparat.',
      noticeEn: 'Disables the service contract function on the device.',
    ),
  ];
}
