part of 'tremol_settings.dart';

/// Romanian protocol §2.11. The subcommands are fixed here. Password commands
/// have no read packet. Save is separate on the wire and shares the write session.
List<_Setting> _networkSettings() {
  const enabled = _Field('value', 'Activat', 'Enabled', 'boolean');
  const tcp = ['lan|wifi'];
  const wifi = ['wifi'], bt = ['bluetooth'], gprs = ['gprs'];
  _Field string(String ro, String en, int n, {bool secret = false}) =>
      _Field('value', ro, en, secret ? 'password' : 'text', maxLength: n);
  _Setting net(
    String id,
    String ro,
    String en,
    String op,
    _Field field, {
    bool length = false,
    bool save = false,
    bool writable = true,
    List<String> modules = const [],
    String Function(String)? encode,
    String Function(String)? decode,
  }) {
    final connectionChange =
        writable &&
        (op.startsWith('Z;') ||
            op.startsWith('W;') ||
            op.startsWith('T;') ||
            op.startsWith('B;'));
    return _Setting(
      id,
      'network',
      ro,
      en,
      [field],
      modules: modules,
      noticeRo: connectionChange
          ? 'Dacă modificarea afectează conexiunea curentă, actualizează adresa, parola sau asocierea în Companion înainte de reconectare.'
          : null,
      noticeEn: connectionChange
          ? 'If this changes the current connection, update the address, password or pairing in Companion before reconnecting.'
          : null,
      saveNetwork: save,
      read: field.type == 'password'
          ? null
          : (s, v) => _Packet.text(0x4e, 'R;$op'),
      decode: field.type == 'password'
          ? null
          : (data, s) {
              final parts = _parts(data, length ? 2 : 1, prefix: 'R;$op');
              var value = parts.last;
              if (length) {
                final size = int.tryParse(parts.first);
                if (size == null ||
                    size < 0 ||
                    size > value.length ||
                    value.substring(size).trim().isNotEmpty) {
                  throw const FormatException('Lungime de rețea invalidă.');
                }
                value = value.substring(0, size);
              }
              if (decode != null) value = decode(value);
              return {
                'value': switch (field.type) {
                  'boolean' => _bit(value),
                  'integer' => int.parse(value),
                  _ => value,
                },
              };
            },
      write: !writable
          ? null
          : (s, v) {
              var value = field.type == 'boolean'
                  ? (v['value'] == true ? '1' : '0')
                  : v['value'].toString();
              if (encode != null) value = encode(value);
              return _Packet.text(
                0x4e,
                'P;$op;${length ? '${value.length};' : ''}$value',
              );
            },
    );
  }

  String ipv4(String value, {required bool padded}) {
    final octets = value.split('.');
    if (octets.length != 4 ||
        octets.any(
          (n) => !RegExp(r'^\d{1,3}$').hasMatch(n) || int.parse(n) > 255,
        )) {
      throw const FormatException('Adresă IPv4 invalidă.');
    }
    return octets
        .map((n) => padded ? _digits(int.parse(n), 3) : int.parse(n).toString())
        .join('.');
  }

  String mac(String value) {
    if (!RegExp(r'^[0-9a-fA-F]{12}$').hasMatch(value)) {
      throw const FormatException('Adresa MAC necesită 12 cifre hexazecimale.');
    }
    return value.toUpperCase();
  }

  _Setting modules(String id, String ro, String en, String option) {
    const fields = [
      _Field('lan', 'Ethernet', 'Ethernet', 'boolean'),
      _Field('wifi', 'Wi-Fi', 'Wi-Fi', 'boolean'),
      _Field('gprs', 'GPRS', 'GPRS', 'boolean'),
      _Field('bluetooth', 'Bluetooth', 'Bluetooth', 'boolean'),
    ];
    return _Setting(
      id,
      'network',
      ro,
      en,
      fields,
      read: (s, v) => _Packet.text(0x4e, 'R;D;$option'),
      decode: (data, s) {
        final items = _parts(data, 4, prefix: 'R;D;$option');
        return {
          for (var i = 0; i < fields.length; i++) fields[i].key: _bit(items[i]),
        };
      },
    );
  }

  return [
    modules('networkModules', 'Module instalate', 'Installed modules', 'D'),
    modules(
      'firmwareModules',
      'Module acceptate de firmware',
      'Firmware module support',
      'S',
    ),
    net(
      'tcpPassword',
      'Parolă TCP',
      'TCP password',
      'Z;1',
      string('Parolă nouă', 'New password', 100, secret: true),
      length: true,
      save: true,
      modules: tcp,
    ),
    net(
      'tcpAutoStart',
      'Pornire automată TCP',
      'TCP auto-start',
      'Z;2',
      enabled,
      save: true,
      modules: tcp,
    ),
    net(
      'dhcp',
      'Adresare automată DHCP',
      'Automatic addressing (DHCP)',
      'T;1',
      enabled,
      save: true,
      modules: tcp,
    ),
    for (final a in [
      ('ipAddress', 'Adresă IP', 'IP address', '2'),
      ('subnetMask', 'Mască de rețea', 'Subnet mask', '3'),
      ('gateway', 'Gateway', 'Gateway', '4'),
      ('dns', 'Server DNS', 'DNS server', '5'),
    ])
      net(
        a.$1,
        a.$2,
        a.$3,
        'T;${a.$4}',
        string(a.$2, a.$3, 15),
        save: true,
        modules: tcp,
        encode: (v) => ipv4(v, padded: true),
        decode: (v) => ipv4(v, padded: false),
      ),
    net(
      'wifiName',
      'Nume rețea Wi-Fi',
      'Wi-Fi network name',
      'W;N',
      string('Nume rețea', 'Network name', 100),
      length: true,
      save: true,
      modules: wifi,
    ),
    net(
      'wifiPassword',
      'Parolă Wi-Fi',
      'Wi-Fi password',
      'W;P',
      string('Parolă nouă', 'New password', 100, secret: true),
      length: true,
      save: true,
      modules: wifi,
    ),
    net(
      'tcpModule',
      'Interfață TCP',
      'TCP interface',
      'Z;U',
      const _Field(
        'value',
        'Modul',
        'Module',
        'select',
        options: ['1', '2'],
        optionLabels: {'1': ('Ethernet', 'Ethernet'), '2': ('Wi-Fi', 'Wi-Fi')},
      ),
      save: true,
      modules: ['lan', 'wifi'],
    ),
    net(
      'tcpTimeout',
      'Timp de inactivitate TCP',
      'TCP idle timeout',
      'Z;I',
      const _Field(
        'value',
        'Secunde (0 = nelimitat)',
        'Seconds (0 = unlimited)',
        'integer',
        min: 0,
        max: 7200,
      ),
      encode: (v) => v.padLeft(4, '0'),
      save: true,
      modules: tcp,
    ),
    net(
      'bluetoothPassword',
      'Parolă Bluetooth',
      'Bluetooth password',
      'B;P',
      string('Parolă nouă', 'New password', 100, secret: true),
      length: true,
      modules: bt,
    ),
    net(
      'bluetoothEnabled',
      'Activare Bluetooth',
      'Bluetooth enabled',
      'B;S',
      enabled,
      modules: bt,
    ),
    net(
      'macAddress',
      'Adresă MAC',
      'MAC address',
      'T;6',
      string('Adresă MAC', 'MAC address', 12),
      encode: mac,
      decode: mac,
      modules: tcp,
    ),
    net(
      'gprsApn',
      'Punct de acces GPRS',
      'GPRS access point',
      'G;A',
      string('APN', 'APN', 100),
      length: true,
      save: true,
      modules: gprs,
    ),
    net(
      'gprsUser',
      'Utilizator GPRS',
      'GPRS username',
      'G;U',
      string('Utilizator', 'Username', 100),
      length: true,
      save: true,
      modules: gprs,
    ),
    net(
      'gprsPassword',
      'Parolă GPRS',
      'GPRS password',
      'G;P',
      string('Parolă nouă', 'New password', 100, secret: true),
      length: true,
      save: true,
      modules: gprs,
    ),
    net(
      'serverAddress',
      'Adresă server fiscal',
      'Fiscal server address',
      'S;S',
      string('Adresă', 'Address', 100),
      length: true,
      writable: false,
    ),
    net(
      'qrServerAddress',
      'Adresă server QR',
      'QR server address',
      'S;Q',
      string('Adresă', 'Address', 60),
      length: true,
    ),
    net(
      'serverPassword',
      'Parolă ECRS',
      'ECRS password',
      'S;B',
      string('Parolă nouă', 'New password', 64, secret: true),
      length: true,
    ),
    net(
      'serverModule',
      'Conexiune server fiscal',
      'Fiscal server connection',
      'S;E',
      const _Field(
        'value',
        'Modul',
        'Module',
        'select',
        options: ['0', '1'],
        optionLabels: {'0': ('GSM', 'GSM'), '1': ('Ethernet', 'Ethernet')},
      ),
    ),
    net(
      'gprsSignal',
      'Semnal GPRS',
      'GPRS signal',
      'G;S',
      string('Semnal', 'Signal', 3),
      writable: false,
      modules: gprs,
    ),
    net(
      'ecrProfile',
      'Profil fiscal',
      'Fiscal profile',
      'S;Y',
      const _Field('value', 'Profil', 'Profile', 'select', options: ['0', '1']),
      writable: false,
    ),
    net(
      'profileActiveDate',
      'Data activării profilului',
      'Profile activation date',
      'S;D',
      const _Field('value', 'Data', 'Date', 'date'),
      writable: false,
      decode: (v) {
        if (!RegExp(r'^\d{8}$').hasMatch(v)) {
          throw const FormatException('Dată profil invalidă.');
        }
        return '${v.substring(4)}-${v.substring(2, 4)}-${v.substring(0, 2)}';
      },
    ),
    net(
      'profileSendAfterZ',
      'Transmitere după raportul Z',
      'Send after Z report',
      'S;Z',
      enabled,
      writable: false,
    ),
    net(
      'profileConnectionPeriod',
      'Intervalul de conectare al profilului',
      'Profile connection period',
      'S;P',
      const _Field('value', 'Interval', 'Period', 'integer', min: 0, max: 9999),
      writable: false,
    ),
  ];
}
