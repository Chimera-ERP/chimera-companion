import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'fiscal_settings_command.dart';

String canonicalJson(dynamic value) {
  if (value is List) return '[${value.map(canonicalJson).join(',')}]';
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return '{${keys.map((key) => '${jsonEncode(key)}:${canonicalJson(value[key])}').join(',')}}';
  }
  return jsonEncode(value);
}

String hardwarePayloadHash(dynamic value) =>
    sha256.convert(utf8.encode(canonicalJson(value))).toString();

/// Polling never turns a lost response into permission to dispatch again.
class ErpCommands {
  ErpCommands({
    required this.post,
    required this.verify,
    required this.dispatch,
    required this.recover,
    required this.sign,
  });
  final Future<Map<String, dynamic>> Function(String, Map<String, Object?>)
  post;
  final Map<String, dynamic> Function(String, Map<String, dynamic>) verify;
  final Future<Map<String, Object?>> Function(
    Map<String, dynamic>,
    Map<String, dynamic>,
  ) dispatch,
      recover;
  final Future<String> Function(String) sign;
  final _pendingSettings =
      <String, ({Map<String, Object?> envelope, DateTime expires})>{};
  static const _settingsResultPath =
      '/api/devices/companion/management/fiscal-settings/result';

  Future<void> _sendSettingsResult(String id) async {
    final pending = _pendingSettings[id]!;
    if (pending.expires.isAfter(DateTime.now())) {
      try {
        await post(_settingsResultPath, pending.envelope);
      } catch (_) {
        return; // Retry the same signed acknowledgement, never the hardware command.
      }
    }
    _pendingSettings.remove(id);
  }

  Future<void> _settings(
    Map<String, dynamic> grant,
    Map<String, dynamic> payload,
  ) async {
    final id = grant['commandId'] as String;
    final operation = (grant['operations'] as List).single as String;
    if (_pendingSettings.containsKey(id)) {
      await _sendSettingsResult(id);
      return;
    }
    Map<String, Object?> result = {'outcome': 'unknown'};
    if (grant['dispatch'] == true) {
      try {
        result = await dispatch(grant, payload);
      } on FormatException {
        result = {'outcome': 'rejected'};
      } catch (_) {
        result = {'outcome': 'unknown'};
      }
    }
    final message = jsonEncode({
      'commandId': id,
      'operation': operation,
      'equipmentId': grant['equipmentId'],
      'outcome': result['outcome'],
      if (result['outcome'] == 'succeeded' && operation == 'fiscalSettingsRead')
        'settingValues': result['settingValues'],
      if (result['outcome'] == 'succeeded' &&
          operation == 'fiscalSettingsCatalog')
        'settingsCatalog': result['settingsCatalog'],
      if (result['outcome'] == 'rejected')
        'message': 'Comanda de configurare a fost refuzată.',
      if (result['outcome'] == 'unknown')
        'message': 'Rezultat neconfirmat. Verifică setarea pe casă.',
    });
    final envelope = {'message': message, 'signature': await sign(message)};
    // Keep an unacknowledged result briefly in RAM; never put the returned
    // values or an operator-supplied selector into the diagnostic outbox.
    _pendingSettings[id] = (
      envelope: envelope,
      expires: DateTime.now().add(const Duration(minutes: 2)),
    );
    await _sendSettingsResult(id);
  }

  Future<void>? _polling;
  Future<void> poll() =>
      _polling ??= _poll().whenComplete(() => _polling = null);
  Future<void> _poll() async {
    for (final id in _pendingSettings.keys.toList()) {
      await _sendSettingsResult(id);
    }
    final response = await post('/api/devices/companion/management/pull', {
      if (_pendingSettings.isEmpty) 'erpSettingsVersion': 1,
    });
    for (final item in response['commands'] as List? ?? []) {
      final payload = Map<String, dynamic>.from(item['payload']);
      final grant = verify(item['ticket'] as String, payload);
      if (grant['commandId'] != item['id'] ||
          !(grant['operations'] as List).contains(item['operation'])) {
        throw const FormatException('ERP command scope mismatch');
      }
      if (fiscalSettingsOperations.contains(item['operation'])) {
        await _settings(grant, payload);
        continue;
      }
      final result = grant['dispatch'] == true
          ? await dispatch(grant, payload)
          : await recover(grant, payload);
      final message = jsonEncode({...result, 'commandId': item['id']});
      await post('/api/devices/companion/management/result', {
        'message': message,
        'signature': await sign(message),
      });
    }
  }
}
