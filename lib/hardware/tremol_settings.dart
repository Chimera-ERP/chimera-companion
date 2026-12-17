import 'dart:convert';
import 'dart:typed_data';
import 'connection.dart';
import 'text_encoding.dart';

part 'tremol_register_settings.dart';
part 'tremol_network_settings.dart';
part 'tremol_printer_settings.dart';

typedef _Values = Map<String, dynamic>;
typedef _Encode = _Packet Function(_Values selector, _Values values);
typedef _Decode =
    Map<String, Object?> Function(List<int> data, _Values selector);

class TremolSettingWriteUnknown implements Exception {
  const TremolSettingWriteUnknown();
  @override
  String toString() =>
      'Rezultat incert. Verifică setarea pe aparat înainte de a o retransmite.';
}

class _Packet {
  const _Packet(this.command, this.data);
  _Packet.text(this.command, String payload)
    : data = encodeFiscalText(payload, maxBytes: 220);
  final int command;
  final List<int> data;
}

class _Field {
  const _Field(
    this.key,
    this.ro,
    this.en,
    this.type, {
    this.min,
    this.max,
    this.maxLength,
    this.options,
    this.required = true,
    this.allowEmpty = false,
    this.optionLabels,
    this.bitmapWidth,
  });
  final String key, ro, en, type;
  final bool required, allowEmpty;
  final num? min, max;
  final int? maxLength, bitmapWidth;
  final List<String>? options;
  final Map<String, (String, String)>? optionLabels;
  Map<String, Object?> get json => {
    'key': key,
    'labelRo': ro,
    'labelEn': en,
    'type': type,
    'required': required,
    if (min != null) 'min': min,
    if (max != null) 'max': max,
    if (maxLength != null) 'maxLength': maxLength,
    if (type == 'password') 'writeOnly': true,
    if (allowEmpty) 'allowEmpty': true,
    if (bitmapWidth != null) ...{
      'width': bitmapWidth,
      'height': 80,
      'exactBytes': 62 + bitmapWidth! * 10,
      'accept': '.bmp,image/bmp',
    },
    if (options != null)
      'options': [
        for (final option in options!)
          {
            'value': option,
            'labelRo': optionLabels?[option]?.$1 ?? option,
            'labelEn': optionLabels?[option]?.$2 ?? option,
          },
      ],
  };
  dynamic validate(dynamic value) {
    Never invalid() => throw FormatException('Valoare invalidă pentru $ro.');
    if (bitmapWidth != null) {
      final size = 62 + bitmapWidth! * 10;
      if (value is! String || value.length != 4 * ((size + 2) ~/ 3)) invalid();
      final bytes = base64.decode(value);
      if (bytes.length != size || base64.encode(bytes) != value) invalid();
      final header = ByteData.sublistView(bytes);
      int word(int offset) => header.getUint16(offset, Endian.little);
      int dword(int offset) => header.getUint32(offset, Endian.little);
      if (word(0) != 0x4d42 ||
          dword(2) != size ||
          dword(6) != 0 ||
          dword(10) != 62 ||
          dword(14) != 40 ||
          dword(18) != bitmapWidth ||
          dword(22) != 80 ||
          word(26) != 1 ||
          word(28) != 1 ||
          dword(30) != 0 ||
          ![0, size - 62].contains(dword(34)) ||
          ![0, 2].contains(dword(46)) ||
          ![0, 2].contains(dword(50)) ||
          !((dword(54) == 0 && dword(58) == 0xffffff) ||
              (dword(54) == 0xffffff && dword(58) == 0))) {
        invalid();
      }
      return bytes;
    }
    if (type == 'boolean') return value is bool ? value : invalid();
    if (type == 'integer') {
      if (value is! int ||
          (min != null && value < min!) ||
          (max != null && value > max!)) {
        invalid();
      }
      return value;
    }
    if (type == 'decimal' && value is num && value.isFinite) {
      value = value.toString();
    }
    if (value is! String ||
        (!allowEmpty && value.isEmpty) ||
        value.contains(';')) {
      invalid();
    }
    try {
      encodeFiscalText(value, maxBytes: maxLength ?? 220);
    } on ArgumentError {
      invalid();
    }
    if (options != null && !options!.contains(value)) invalid();
    if (type == 'decimal') {
      if (!RegExp(r'^-?\d+(\.\d+)?$').hasMatch(value)) invalid();
      final number = double.tryParse(value);
      if (number == null ||
          !number.isFinite ||
          (min != null && number < min!) ||
          (max != null && number > max!)) {
        invalid();
      }
    }
    if (type == 'date' || type == 'datetime') {
      _localDate(value, dateOnly: type == 'date');
    }
    return value;
  }
}

DateTime _localDate(String value, {bool dateOnly = false}) {
  final format = dateOnly
      ? RegExp(r'^20\d\d-\d\d-\d\d$')
      : RegExp(r'^20\d\d-\d\d-\d\dT\d\d:\d\d(:\d\d)?$');
  final date = DateTime.tryParse(
    '${value.length == 10 ? '${value}T00:00' : value}Z',
  );
  if (!format.hasMatch(value) ||
      date == null ||
      !date.toIso8601String().startsWith(value)) {
    throw const FormatException('Dată calendaristică invalidă.');
  }
  return date;
}

class _Setting {
  const _Setting(
    this.id,
    this.group,
    this.ro,
    this.en,
    this.fields, {
    this.selectors = const [],
    this.write,
    this.read,
    this.decode,
    this.zeroDay = false,
    this.zeroOperators = false,
    this.noticeRo,
    this.noticeEn,
    this.saveNetwork = false,
    this.modules = const [],
  });
  final String id, group, ro, en;
  final List<_Field> fields, selectors;
  final _Encode? write, read;
  final _Decode? decode;
  final String? noticeRo, noticeEn;
  final bool zeroDay, zeroOperators, saveNetwork;
  final List<String> modules;
  Map<String, Object?> get json => {
    'id': id,
    'group': group,
    'labelRo': ro,
    'labelEn': en,
    'fields': [for (final f in fields) f.json],
    if (selectors.isNotEmpty) 'selectors': [for (final f in selectors) f.json],
    'canRead': read != null,
    'canWrite': write != null,
    if (noticeRo != null) 'noticeRo': noticeRo,
    if (noticeEn != null) 'noticeEn': noticeEn,
  };
}

class TremolSettings {
  TremolSettings(FiscalModel model)
    : _entries = model == FiscalModel.datecsDp25
          ? []
          : [
              ..._printerSettings(model),
              ..._registerSettings(model),
              ..._networkSettings(),
            ];
  final List<_Setting> _entries;
  List<Map<String, Object?>> get catalog => [for (final s in _entries) s.json];
  _Setting _entry(String id) => _entries.firstWhere(
    (s) => s.id == id,
    orElse: () => throw const FormatException('Setare necunoscută.'),
  );
  _Values _validate(List<_Field> fields, _Values input) {
    if (input.keys.any((key) => !fields.any((f) => f.key == key))) {
      throw const FormatException('Câmp de setări necunoscut.');
    }
    final output = <_Field, dynamic>{};
    for (final f in fields) {
      if (!input.containsKey(f.key)) {
        if (f.required) throw FormatException('Câmp obligatoriu: ${f.ro}.');
        continue;
      }
      output[f] = f.validate(input[f.key]);
    }
    return {for (final e in output.entries) e.key.key: e.value};
  }

  ({int command, List<int> data}) readPacket(
    String id,
    Map<String, dynamic> selector,
  ) {
    final s = _entry(id);
    if (s.read == null) throw const FormatException('Citire indisponibilă.');
    final p = s.read!(_validate(s.selectors, selector), {});
    return (command: p.command, data: p.data);
  }

  ({int command, List<int> data}) writePacket(
    String id,
    Map<String, dynamic> selector,
    Map<String, dynamic> values,
  ) {
    final s = _entry(id);
    if (s.write == null) throw const FormatException('Scriere indisponibilă.');
    final p = s.write!(
      _validate(s.selectors, selector),
      _validate(s.fields, values),
    );
    return (command: p.command, data: p.data);
  }

  Map<String, Object?> decode(
    String id,
    Map<String, dynamic> selector,
    List<int> bytes,
  ) {
    final s = _entry(id);
    if (s.decode == null) throw const FormatException('Citire indisponibilă.');
    final output = s.decode!(bytes, _validate(s.selectors, selector));
    return {
      for (final f in s.fields)
        if (f.type != 'password' && output.containsKey(f.key))
          f.key: f.type == 'text' && output[f.key] == ''
              ? ''
              : f.validate(output[f.key]),
    };
  }

  void checkReports(String id, Map<String, dynamic> status) {
    final s = _entry(id);
    if ((s.zeroDay && status['dailyReportNonZero'] != false) ||
        (s.zeroOperators && status['operatorReportNonZero'] != false)) {
      throw const FormatException(
        'Închide raportul necesar înainte de a modifica setarea.',
      );
    }
  }

  bool requiresNetworkSave(String id) => _entry(id).saveNetwork;
  List<String> requiredModules(String id) => _entry(id).modules;

  // RO 2.5.11 returns one fixed CP1252 field. Measure before trimRight.
  // The vendor ReadFooter descriptor allows up to 64 bytes.
  int? footerWidth(Map<String, dynamic> selector, List<int> reply) {
    final request = readPacket('footer', selector);
    final prefix = decodeFiscalText(request.data);
    final field = _parts(reply, 1, prefix: prefix).single;
    if (field.length > 64) {
      throw const FormatException('Lungime de subsol invalidă.');
    }
    if (field.length < 32) return null;
    if (!field.endsWith(' ') && field.length != 48) return null;
    return field.length;
  }

  List<int> footerData(
    Map<String, dynamic> selector,
    Map<String, dynamic> values,
    List<int> reply,
  ) {
    final width = footerWidth(selector, reply);
    // An unpadded (including empty) reply does not advertise a new width.
    // Preserve the model's serializer in that case.
    if (width == null) return writePacket('footer', selector, values).data;
    final text = _validate(_entry('footer').fields, values)['text'] as String;
    final content = text.replaceFirst(RegExp(r' +$'), '');
    if (content.length > width) {
      throw const FormatException('Textul nu încape pe rândul de subsol.');
    }
    return [
      ...readPacket('footer', selector).data,
      59,
      ...encodeFiscalText(content.padRight(width), maxBytes: width),
    ];
  }
}

List<String> _parts(List<int> bytes, int count, {String? prefix}) {
  final fields = decodeFiscalText(bytes).split(';');
  if (prefix != null) {
    final parts = prefix.split(';');
    if (fields.length < parts.length ||
        List.generate(
          parts.length,
          (i) => fields[i] == parts[i],
        ).contains(false)) {
      throw const FormatException('Identificator răspuns incorect.');
    }
    fields.removeRange(0, parts.length);
  }
  if (fields.length == count + 1 && fields.last.isEmpty) fields.removeLast();
  if (fields.length != count) {
    throw const FormatException('Răspuns de configurare incomplet.');
  }
  return fields;
}

bool _bit(String bit) => switch (bit) {
  '0' => false,
  '1' => true,
  _ => throw const FormatException('Indicator invalid.'),
};
String _digits(int n, int width) => n.toString().padLeft(width, '0');
