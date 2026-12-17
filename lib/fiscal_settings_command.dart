const fiscalSettingsOperations = [
  'fiscalSettingsCatalog',
  'fiscalSettingsRead',
  'fiscalSettingsWrite',
];

/// Validate the POS-signed payload before adding authenticated actor identity.
void validateFiscalSettingsCommand(
  String operation,
  Map<String, dynamic> payload,
) {
  final write = operation == 'fiscalSettingsWrite';
  if (operation == 'fiscalSettingsCatalog' && payload.isEmpty) return;
  if (operation == 'fiscalSettingsCatalog' ||
      payload.length != (write ? 4 : 2) ||
      payload['settingId'] is! String ||
      !RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,63}$').hasMatch(payload['settingId']) ||
      payload['selector'] is! Map<String, dynamic> ||
      (write &&
          (payload['confirmed'] != true ||
              payload['values'] is! Map<String, dynamic>))) {
    throw const FormatException('Invalid settings command');
  }
}
