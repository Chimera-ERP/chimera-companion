import 'dart:convert';
import 'package:chimera_companion/hardware/connection.dart';
import 'package:chimera_companion/hardware/tremol_settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final fp = TremolSettings(FiscalModel.tremolFp21);
  const number = {'number': 7};
  test(
    'department reply retains both parts of the name and ignores sales turnover on edits',
    () {
      final name = 'Department'.padRight(20) + 'Second'.padRight(14);
      final data = fp.decode(
        'department',
        number,
        ascii.encode(
          '07;$name;B;99.99;1.000;23;04-12-2026 10:01;12.50;5;1234.50',
        ),
      );
      expect(data, {
        'name': 'Department',
        'additionalName': 'Second',
        'vatClass': 'B',
        'price': '12.50',
        'priceMode': '5',
        'category': '1234.50',
      });
      final cmd = fp.writePacket('department', number, data);
      expect(cmd.command, 0x47);
      expect(
        ascii.decode(cmd.data),
        '07;${'Department'.padRight(20)};B;12.50;5;1234.50;${'Second'.padRight(14)}',
      );
      expect(
        () => fp.writePacket('department', number, {
          ...data,
          'name': 'first;second',
        }),
        throwsFormatException,
      );
    },
  );

  test(
    'PLU general edits preserve single transaction and the raw department byte',
    () {
      final fields = fp.decode('pluGeneral', number, [
        ...ascii.encode('00007;1;Coffee;20.10;0;B;'),
        0x81,
        ...ascii.encode(';1;0.00;100.00;5.000;002;10-12-2026 17:00;1;0.00'),
      ]);
      expect(fields['department'], 1);
      expect(fields['single'], true);
      final cmd = fp.writePacket('pluGeneral', number, fields);
      expect(cmd.command, 0x4b);
      expect(cmd.data, [
        ...ascii.encode('00007;1;${'Coffee'.padRight(34)};20.10;0;B;'),
        0x81,
        ...ascii.encode(';1;0.00;1'),
      ]);
      expect(
        () =>
            fp.writePacket('pluGeneral', number, {...fields, 'department': 20}),
        throwsFormatException,
      );
    },
  );

  test(
    'PLU identity and subsection are verified before using returned data',
    () {
      expect(ascii.decode(fp.readPacket('pluBarcode', number).data), '00007;3');
      expect(
        () => fp.decode(
          'pluBarcode',
          number,
          ascii.encode('00008;3;0000000000007'),
        ),
        throwsFormatException,
      );
      expect(
        () => fp.decode(
          'pluBarcode',
          number,
          ascii.encode('00007;1;0000000000007'),
        ),
        throwsFormatException,
      );
      expect(
        ascii.decode(
          fp.writePacket('pluBarcode', number, {
            'barcode': '0000000000007',
          }).data,
        ),
        '00007;3;0000000000007',
      );
      expect(
        () => fp.writePacket('pluBarcode', number, {'barcode': '123'}),
        throwsFormatException,
      );
      expect(
        ascii.decode(
          fp.writePacket('pluQuantity', number, {
            'quantity': '-0.125',
            'mode': '2',
          }).data,
        ),
        '00007;2;-0.125;2',
      );
      expect(
        () => fp.writePacket('pluQuantity', number, {
          'quantity': '3.14159',
          'mode': '2',
        }),
        throwsFormatException,
      );
      expect(
        ascii.decode(
          fp.writePacket('pluPrice', number, {
            'price': '9.99',
            'priceMode': '2',
            'taxNumber': '1',
            'taxAmount': '0.00',
          }).data,
        ),
        '00007;4;9.99;2;1;0.00',
      );
      expect(
        ascii.decode(
          fp.writePacket('pluCategory', number, {'category': '1234.50'}).data,
        ),
        '00007;5;1234.50',
      );
    },
  );

  test(
    'customer updates preserve all printed lines and require an explicit empty replacement',
    () {
      const reply = 'R;007;RO12345;Example;Cafe street;;;;Evening;12.00';
      final data = fp.decode('customer', number, ascii.encode(reply));
      expect(data, {
        'vatNumber': 'RO12345',
        'name': 'Example',
        'address': 'Cafe street',
        'line1': '',
        'line2': '',
        'line3': '',
        'line4': 'Evening',
      });
      final encoded = ascii
          .decode(fp.writePacket('customer', number, data).data)
          .split(';');
      expect(encoded.length, 9);
      expect(encoded[0], 'P');
      expect(encoded[1], '007');
      expect(encoded.sublist(2).map((s) => s.length), [
        15,
        30,
        30,
        20,
        20,
        20,
        20,
      ]);
      expect(encoded.last.trimRight(), 'Evening');
      final missing = Map<String, Object?>.of(data)..remove('line4');
      expect(
        () => fp.writePacket('customer', number, missing),
        throwsFormatException,
      );
    },
  );

  test(
    'service date and message reads discard the echoed service credential',
    () {
      const selector = {'servicePassword': 'abc456'};
      expect(
        ascii.decode(fp.readPacket('serviceExpiry', selector).data),
        'L;R;abc456;1',
      );
      expect(
        fp.decode(
          'serviceExpiry',
          selector,
          ascii.encode('L;R;abc456;1;29-02-2028'),
        ),
        {'expiry': '2028-02-29'},
      );
      expect(
        () => fp.decode(
          'serviceExpiry',
          selector,
          ascii.encode('L;R;abc456;1;31-02-2028'),
        ),
        throwsFormatException,
      );
      final messages = fp.decode(
        'serviceMessages',
        selector,
        ascii.encode('L;R;abc456;3;Call;Service;'),
      );
      expect(messages, {'line1': 'Call', 'line2': 'Service', 'line3': ''});
      expect(
        ascii.decode(
          fp.writePacket('serviceMessages', selector, messages).data,
        ),
        'L;P;abc456;3;Call;Service;',
      );
      expect(
        ascii.decode(
          fp.writePacket('serviceExpiry', selector, {
            'expiry': '2028-02-29',
          }).data,
        ),
        'L;P;abc456;1;29-02-2028',
      );
      expect(
        ascii.decode(
          fp.writePacket('disableServiceContract', selector, {}).data,
        ),
        'L;P;abc456;2',
      );
      expect(
        () => fp.writePacket('disableServiceContract', {}, {}),
        throwsFormatException,
      );
    },
  );

  test(
    'charge name and invoice copy count use their own selectors and ranges',
    () {
      expect(
        fp.decode(
          'otherChargeName',
          number,
          ascii.encode('A;R;7;Charge      '),
        ),
        {'name': 'Charge'},
      );
      expect(
        ascii.decode(
          fp.writePacket('otherChargeName', number, {'name': 'Charge'}).data,
        ),
        'A;P;7;Charge      ',
      );
      expect(ascii.decode(fp.readPacket('invoiceCopies', {}).data), 'D;R');
      expect(fp.decode('invoiceCopies', {}, ascii.encode('D;R;5')), {
        'copies': 5,
      });
      expect(
        ascii.decode(fp.writePacket('invoiceCopies', {}, {'copies': 0}).data),
        'D;W;0',
      );
      expect(
        () => fp.writePacket('invoiceCopies', {}, {'copies': 6}),
        throwsFormatException,
      );
    },
  );
}
