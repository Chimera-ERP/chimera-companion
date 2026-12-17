import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'device_identity.dart';
import 'offline_grant.dart';
import 'operator_assertion.dart';
import 'pos_operator_session.dart';
import 'sale_admission.dart';
import 'payment_rejection.dart';
import '../erp_commands.dart';
import '../fiscal_settings_command.dart';

typedef RefreshTrust = Future<Map<String, dynamic>> Function();

/// All local command authorization is decided here, before hardware dispatch.
class OfflineSession {
  OfflineSession({
    required this.file,
    required this.org,
    required this.location,
    required this.companion,
    required this.identity,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;
  final File file;
  final String org, location, companion;
  final DeviceIdentity identity;
  final DateTime Function() _now;
  static bool _sameKey(dynamic a, dynamic b) =>
      a is Map &&
      b is Map &&
      ['kty', 'crv', 'x', 'y'].every((field) => a[field] == b[field]);
  Map<String, dynamic> _trust = {};
  late Map<String, dynamic> _publicKey;
  AuthorizationClock _clock = AuthorizationClock();
  final Map<String, DateTime> _challenges = {};
  final Set<String> _locallyRevoked = {};
  Map<String, dynamic> _operatorSessions = {};
  Map<String, dynamic> _operatorCounters = {};
  Future<void> _writing = Future.value();

  Future<void> restore() async {
    _publicKey = await identity.publicKey();
    if (await file.exists()) {
      final data =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      _trust = Map<String, dynamic>.from(data['trust'] ?? {});
      _clock = AuthorizationClock(
        highWater: DateTime.tryParse(data['highWater'] ?? ''),
      );
      _locallyRevoked.addAll(List<String>.from(data['revoked'] ?? []));
      _operatorSessions = Map<String, dynamic>.from(
        data['operatorSessions'] ?? {},
      );
      _operatorCounters = Map<String, dynamic>.from(
        data['operatorCounters'] ?? {},
      );
    }
  }

  Future<void> _persist() {
    final serialized = jsonEncode({
      'trust': _trust,
      'highWater': _clock.highWater?.toIso8601String(),
      'revoked': _locallyRevoked.toList(),
      'operatorSessions': _operatorSessions,
      'operatorCounters': _operatorCounters,
    });
    final operation = _writing.then((_) async {
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.next');
      await temporary.writeAsString(serialized, flush: true);
      await temporary.rename(file.path);
    });
    _writing = operation.catchError((_) {});
    return operation;
  }

  Future<void> updateTrust(Map<String, dynamic> data) async {
    if (data['signing_keys'] is! List || data['peers'] is! List) {
      throw const FormatException('Invalid trust response');
    }
    _trust = data;
    await _persist();
  }

  Future<void> revokeLocally(String pos) async {
    _locallyRevoked.add(pos);
    await _persist();
  }

  OfflineGrantVerifier get _verifier => OfflineGrantVerifier(
    keys: {
      for (final key in (_trust['signing_keys'] as List? ?? []))
        key['kid'] as String: Map<String, dynamic>.from(key),
    },
    org: org,
    location: location,
    companion: companion,
  );
  Map<String, dynamic> _pair(String token, DateTime now) {
    final claims = _verifier.verify(token, kind: 'pair', now: now);
    final peer = (_trust['peers'] as List? ?? [])
        .where((p) => p['pos_id'] == claims['pos'])
        .firstOrNull;
    if (_locallyRevoked.contains(claims['pos']) ||
        (peer != null &&
            (peer['revoked'] == true ||
                peer['version'] != claims['version'])) ||
        claims['sub'] != claims['pos'] ||
        !_sameKey(claims['peer']['jwk'], _publicKey)) {
      throw const FormatException('Pairing revoked or mismatched');
    }
    return claims;
  }

  Map<String, dynamic> verifyConsole(String token, String origin) {
    final claims = _verifier.verify(
      token,
      kind: 'kds-console',
      now: _clock.check(_now()),
    );
    if (claims['version'] != 1 ||
        claims['origin'] != origin ||
        claims['exp'] - claims['iat'] > 60 ||
        jsonEncode(claims['operations']) != '["console"]' ||
        _locallyRevoked.contains(claims['pos']) ||
        !_sameKey(claims['peer']?['jwk'], _publicKey) ||
        claims['cnf']?['jwk'] is! Map) {
      throw const FormatException('Invalid console authorization');
    }
    return claims;
  }

  bool verifyConsoleProof(
    Map<String, dynamic> claims,
    String message,
    String signature,
  ) => _verifier.verifySignature(
    Map<String, dynamic>.from(claims['cnf']['jwk']),
    message,
    signature,
  );

  Future<Map<String, Object?>> challenge(String lease) async {
    final now = _clock.check(_now());
    _pair(lease, now);
    _challenges.removeWhere((_, expiry) => !expiry.isAfter(now));
    if (_challenges.length >= 64) {
      throw StateError('Too many pending challenges');
    }
    final random = Random.secure();
    final nonce = base64Url
        .encode(List.generate(32, (_) => random.nextInt(256)))
        .replaceAll('=', '');
    _challenges[nonce] = now.add(const Duration(seconds: 60));
    await _persist();
    final message = jsonEncode({
      'companion': companion,
      'challenge': nonce,
      'expiresAt': _challenges[nonce]!.millisecondsSinceEpoch,
      'operatorLoginProof': true,
      'posOperatorSession': 1,
    });
    return {'message': message, 'signature': await identity.sign(message)};
  }

  Future<Map<String, dynamic>> authorize(
    Map<String, dynamic> body,
    String origin,
  ) async {
    final now = _clock.check(_now());
    final pair = _pair(body['lease'] as String, now);
    final message = body['message'] as String;
    final proof = jsonDecode(message) as Map<String, dynamic>;
    final nonce = proof['challenge'];
    final expiry = _challenges[nonce];
    if (expiry == null ||
        !expiry.isAfter(now) ||
        proof['companion'] != companion ||
        proof['method'] != 'POST' ||
        proof['origin'] != origin ||
        proof['commandId'] is! String ||
        (proof['commandId'] as String).length > 150 ||
        (proof['commandId'] as String).isEmpty ||
        proof['operation'] is! String ||
        !(pair['operations'] as List).contains(proof['operation']) ||
        !_verifier.verifySignature(
          Map<String, dynamic>.from(pair['cnf']['jwk']),
          message,
          body['signature'] as String,
        )) {
      throw const FormatException('Invalid command proof');
    }
    final payloadJson = body['payloadJson'] as String;
    if (proof['payloadHash'] !=
        sha256.convert(utf8.encode(payloadJson)).toString()) {
      throw const FormatException('Changed command payload');
    }
    // Display snapshots are device-paired, ephemeral public basket data. They
    // cannot call fiscal/payment services and must also clear after logout.
    if (![
      'status',
      'history',
      'customerDisplay',
    ].contains(proof['operation'])) {
      final operator = _verifier.verify(
        body['operatorGrant'] as String,
        kind: 'operator',
        now: now,
      );
      if (operator['pos'] != pair['pos'] ||
          operator['version'] != pair['version'] ||
          !_sameKey(operator['cnf']['jwk'], pair['cnf']['jwk']) ||
          !(operator['operations'] as List).contains(proof['operation'])) {
        throw const FormatException('Operator permission required');
      }
      final policy = operator['webauthn'];
      if (policy is! Map ||
          policy['credentials'] is! List ||
          policy['origin'] != origin) {
        throw const FormatException('Trusted operator passkey policy required');
      }
      late final String credentialId;
      if (body['posOperatorSession'] != null ||
          proof['posSessionHash'] != null) {
        final evidence = body['posOperatorSession'];
        if (evidence is! Map<String, dynamic> ||
            proof['posSessionHash'] !=
                sha256.convert(utf8.encode(jsonEncode(evidence))).toString()) {
          throw const FormatException('Changed POS session evidence');
        }
        final verified = verifyPosOperatorSession(
          evidence: evidence,
          pair: pair,
          operator: operator,
          policy: Map<String, dynamic>.from(policy),
          verifier: _verifier,
          revoked: List<String>.from(_trust['revoked_credentials'] ?? []),
          origin: origin,
          now: now,
        );
        proof['authorizationExpires'] = verified.expiry;
        credentialId = verified.credentialId;
      } else {
        // Compatibility for old POS releases only. New clients never prompt for
        // or create a separate Companion operator session.
        _operatorSessions.removeWhere(
          (_, value) => (value['exp'] as int) <= now.millisecondsSinceEpoch,
        );
        var sessionId = proof['operatorSession'] as String?;
        final saved = sessionId == null ? null : _operatorSessions[sessionId];
        final revoked = List<String>.from(_trust['revoked_credentials'] ?? []);
        if (saved != null) {
          final currentCredential = (policy['credentials'] as List)
              .where((item) => item['id'] == saved['credential'])
              .firstOrNull;
          if (currentCredential != null &&
              currentCredential['expiresAt'] != null &&
              !DateTime.parse(
                currentCredential['expiresAt'] as String,
              ).isAfter(now)) {
            _operatorSessions.remove(sessionId);
            throw const FormatException('Operator credential expired');
          }
        }
        if (saved == null ||
            saved['pos'] != pair['pos'] ||
            saved['operator'] != operator['sub'] ||
            saved['version'] != pair['version'] ||
            saved['origin'] != origin ||
            !(policy['credentials'] as List).any(
              (credential) => credential['id'] == saved['credential'],
            ) ||
            revoked.contains(saved['credential'])) {
          final assertion = body['operatorAssertion'];
          Map<String, dynamic>? login;
          if (body['operatorLoginProof'] is String) {
            login = _verifier.verify(
              body['operatorLoginProof'] as String,
              kind: 'operator_login',
              now: now,
            );
            if (login['sub'] != operator['sub'] ||
                login['pos'] != pair['pos'] ||
                login['version'] != pair['version'] ||
                login['origin'] != origin ||
                !_sameKey(login['cnf']['jwk'], pair['cnf']['jwk']) ||
                (login['exp'] as int) - (login['iat'] as int) > 300) {
              throw const FormatException('Invalid verified operator login');
            }
          }
          if (login == null && assertion is! Map<String, dynamic>) {
            throw const FormatException('Operator authentication required');
          }
          final credential = (policy['credentials'] as List)
              .where(
                (item) =>
                    item['id'] ==
                    (login != null
                        ? login['credential']
                        : (assertion as Map)['id']),
              )
              .firstOrNull;
          if (credential == null || revoked.contains(credential['id'])) {
            throw const FormatException('Active operator credential required');
          }
          final credentialExpiry = credential['expiresAt'] == null
              ? null
              : DateTime.parse(credential['expiresAt'] as String);
          if (credentialExpiry != null && !credentialExpiry.isAfter(now)) {
            throw const FormatException('Operator credential expired');
          }
          final prior = (_operatorCounters[credential['id']] as int?) ?? 0;
          final initial = (credential['counter'] as num).toInt();
          final counter = login != null
              ? (prior > initial ? prior : initial)
              : verifyOperatorAssertion(
                  assertion as Map<String, dynamic>,
                  Map<String, dynamic>.from(credential),
                  Map<String, dynamic>.from(policy),
                  nonce as String,
                  origin,
                  prior > initial ? prior : initial,
                );
          _operatorCounters[credential['id']] = counter;
          if (_operatorSessions.length >= 64) {
            throw const FormatException('Too many operator sessions');
          }
          sessionId = base64UrlEncode(
            List<int>.generate(32, (_) => Random.secure().nextInt(256)),
          ).replaceAll('=', '');
          var grantExpiry = (operator['exp'] as int) * 1000;
          if (credentialExpiry != null &&
              credentialExpiry.millisecondsSinceEpoch < grantExpiry) {
            grantExpiry = credentialExpiry.millisecondsSinceEpoch;
          }
          final sessionExpiry = now
              .add(const Duration(hours: 8))
              .millisecondsSinceEpoch;
          _operatorSessions[sessionId] = {
            'pos': pair['pos'],
            'operator': operator['sub'],
            'credential': credential['id'],
            'version': pair['version'],
            'origin': origin,
            'exp': sessionExpiry < grantExpiry ? sessionExpiry : grantExpiry,
          };
        }
        proof['operatorSession'] = sessionId;
        credentialId = _operatorSessions[sessionId]['credential'] as String;
        proof['authorizationExpires'] = [
          (pair['exp'] as int) * 1000,
          (operator['exp'] as int) * 1000,
          _operatorSessions[sessionId]['exp'] as int,
        ].reduce((a, b) => a < b ? a : b);
      }
      if (fiscalSettingsOperations.contains(proof['operation'])) {
        proof['settingsCredential'] = credentialId;
        proof['settingsPairVersion'] = pair['version'];
      }
      if (proof['operation'] == 'fiscalSettingsWrite') {
        final freshUntil = ((operator['iat'] as int) + 120) * 1000;
        if (freshUntil <= now.millisecondsSinceEpoch) {
          throw const FormatException('Fresh settings authorization required');
        }
        if (freshUntil < (proof['authorizationExpires'] as int)) {
          proof['authorizationExpires'] = freshUntil;
        }
      }
      proof['operatorId'] = operator['sub'];
      proof['operatorName'] = operator['operatorName'];
      proof['checkoutPolicy'] = operator['checkoutPolicy'];
      proof['canResetOperatorReport'] =
          operator['canResetOperatorReport'] == true;
    }
    _challenges.remove(nonce);
    await _persist();
    return {
      ...proof,
      'pos': pair['pos'],
      if (proof['authorizationExpires'] == null)
        'authorizationExpires': (pair['exp'] as int) * 1000,
      'payload': jsonDecode(payloadJson),
      'payloadHash': proof['payloadHash'],
    };
  }

  Future<Map<String, Object?>> result(
    Map<String, Object?> result,
    String payloadHash,
  ) async {
    final message = jsonEncode({
      ...result,
      'companion': companion,
      'payloadHash': payloadHash,
    });
    return {'resultJson': message, 'signature': await identity.sign(message)};
  }

  Map<String, dynamic> verifyErp(String ticket, Map<String, dynamic> payload) {
    final grant = _verifier.verify(
      ticket,
      kind: 'erp',
      now: _clock.check(_now()),
    );
    final operations = grant['operations'] as List;
    if (operations.length != 1 ||
        grant['pos'] != 'erp' ||
        grant['payloadHash'] != hardwarePayloadHash(payload) ||
        !_sameKey(grant['peer']?['jwk'], _publicKey)) {
      throw const FormatException('Invalid ERP hardware authorization');
    }
    final operation = operations.single;
    if (operation == 'rawEcr' &&
        (payload.length != 2 ||
            payload['command'] is! int ||
            !const [0x20, 0x21].contains(payload['command']) ||
            payload['data'] is! List ||
            (payload['data'] as List).isNotEmpty)) {
      throw const FormatException(
        'ERP service diagnostics allow only status and version',
      );
    }
    if (fiscalSettingsOperations.contains(operation)) {
      final uuid = RegExp(
        r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
        caseSensitive: false,
      );
      if (grant['version'] != 1 ||
          grant['commandId'] is! String ||
          !uuid.hasMatch(grant['commandId']) ||
          grant['equipmentId'] is! String ||
          !uuid.hasMatch(grant['equipmentId']) ||
          !['tremolM20', 'tremolFp21'].contains(grant['equipmentModel']) ||
          grant['equipmentVersion'] is! int ||
          grant['equipmentVersion'] < 1 ||
          grant['equipment'] is! String ||
          (grant['equipment'] as String).isEmpty ||
          (grant['sub'] as String).isEmpty ||
          grant['dispatch'] is! bool ||
          grant['exp'] - grant['iat'] > 120 ||
          !_sameKey(grant['cnf']?['jwk'], _publicKey)) {
        throw const FormatException(
          'Invalid ERP fiscal settings authorization',
        );
      }
      validateFiscalSettingsCommand(operation, payload);
    } else if (![
      'nonFiscal',
      'xReport',
      'zReport',
      'rawEcr',
      'companionDiagnostics',
      'companionRefreshAuthorization',
    ].contains(operation)) {
      throw const FormatException('Invalid ERP hardware authorization');
    }
    return grant;
  }

  /// Exact production intents only; this grants no POS/fiscal permissions.
  Future<Map<String, dynamic>> verifyProductionPrint(
    String ticket,
    Map<String, dynamic> payload,
    String origin,
  ) async {
    final grant = _verifier.verify(
      ticket,
      kind: 'production-print',
      now: _clock.check(_now()),
    );
    final operations = grant['operations'] as List;
    if (grant['version'] != 1 ||
        operations.length != 1 ||
        ![
          'productionWorkTicket',
          'productionLabel',
          'productionPrintDiagnostic',
        ].contains(operations.single) ||
        operations.single != payload['operation'] ||
        grant['commandId'] != payload['commandId'] ||
        grant['printerId'] != payload['printerId'] ||
        grant['payloadHash'] != hardwarePayloadHash(payload) ||
        grant['provisional'] != payload['provisional'] ||
        grant['sub'] is! String ||
        (grant['sub'] as String).isEmpty ||
        (grant['pos'] as String).isEmpty ||
        _locallyRevoked.contains(grant['pos']) ||
        grant['origin'] != origin ||
        Uri.tryParse(origin)?.scheme != 'https' ||
        Uri.tryParse(origin)?.origin != origin) {
      throw const FormatException('Invalid production print authorization');
    }
    if (payload['provisional'] != true &&
        (grant['exp'] as int) - (grant['iat'] as int) > 300) {
      throw const FormatException(
        'Online print authorization exceeds five minutes',
      );
    }
    await _persist();
    return grant;
  }

  Future<Map<String, dynamic>> verifyProductionLabel(
    String lease,
    Map<String, dynamic> payload,
    String message,
    String signature,
    String origin,
  ) async {
    final now = _clock.check(_now());
    final grant = _verifier.verify(
      lease,
      kind: 'production-label-lease',
      now: now,
    );
    final scope = grant['labelScope'];
    if (scope is! Map<String, dynamic> ||
        message.length > 16000 ||
        grant['version'] != 1 ||
        grant['operations'] is! List ||
        (grant['operations'] as List).length != 1 ||
        (grant['operations'] as List).single != 'productionLabel' ||
        grant['provisional'] != true ||
        grant['origin'] != origin ||
        Uri.tryParse(origin)?.scheme != 'https' ||
        Uri.tryParse(origin)?.origin != origin ||
        _locallyRevoked.contains(grant['pos']) ||
        (_trust['revoked_credentials'] as List? ?? []).contains(
          grant['credential'],
        ) ||
        !_sameKey(grant['peer']?['jwk'], _publicKey) ||
        grant['payloadHash'] != hardwarePayloadHash(scope) ||
        scope['lease_id'] != grant['session_id'] ||
        scope['operation_id'] != grant['commandId'] ||
        scope['printer_id'] != grant['printerId'] ||
        scope['device_id'] != grant['pos'] ||
        scope['companion_id'] != companion ||
        scope['origin'] != origin ||
        scope['version'] != 1 ||
        scope['max_commands'] is! int ||
        scope['max_commands'] < 1 ||
        scope['max_commands'] > 100 ||
        payload['version'] != 3 ||
        payload['factKind'] != 'offline_output' ||
        payload['operation'] != 'productionLabel' ||
        payload['provisional'] != true ||
        payload['operationId'] != scope['operation_id'] ||
        payload['productId'] != scope['product_id'] ||
        payload['product'] != scope['product'] ||
        payload['unit'] != scope['unit'] ||
        payload['printerId'] != scope['printer_id'] ||
        payload['lot'] != 'LOCAL:${payload['reportId']}' ||
        payload['expiresAt'] != null) {
      throw const FormatException('Provisional output label scope mismatch');
    }
    final proof = jsonDecode(message);
    if (proof is! Map<String, dynamic> ||
        proof.length != 5 ||
        proof['version'] != 1 ||
        proof['leaseId'] != scope['lease_id'] ||
        proof['commandId'] != payload['commandId'] ||
        proof['payloadHash'] != hardwarePayloadHash(payload) ||
        proof['origin'] != origin ||
        grant['cnf']?['jwk'] is! Map<String, dynamic> ||
        !_verifier.verifySignature(
          Map<String, dynamic>.from(grant['cnf']['jwk']),
          message,
          signature,
        )) {
      throw const FormatException(
        'Bound KDS device signature required for measured output',
      );
    }
    BigInt decimal(dynamic value) {
      if (value is! String ||
          !RegExp(r'^\d{1,12}(\.\d{1,6})?$').hasMatch(value)) {
        throw const FormatException(
          'Explicit bounded decimal measurement required',
        );
      }
      final parts = value.split('.');
      return BigInt.parse(parts[0]) * BigInt.from(1000000) +
          BigInt.parse((parts.length == 1 ? '' : parts[1]).padRight(6, '0'));
    }

    final quantity = decimal(payload['quantity']);
    final measured = DateTime.tryParse(payload['producedAt'] as String? ?? '');
    final started = DateTime.tryParse(scope['not_before'] as String? ?? '');
    final expires = DateTime.tryParse(scope['expires_at'] as String? ?? '');
    if (quantity <= BigInt.zero ||
        quantity > decimal(scope['max_quantity_decimal']) ||
        measured == null ||
        started == null ||
        expires == null ||
        measured.isBefore(started) ||
        measured.isAfter(now.add(const Duration(seconds: 5))) ||
        !expires.isAfter(now) ||
        expires.millisecondsSinceEpoch > (grant['exp'] as int) * 1000) {
      throw const FormatException(
        'Measured output exceeds label lease quantity or time bounds',
      );
    }
    await _persist();
    return grant;
  }

  Future<Map<String, Object?>> paymentEvidence(
    String command,
    Map<String, dynamic> payload,
    String reference,
  ) async {
    final message = jsonEncode({
      'org': org,
      'location': location,
      'paymentCompanion': companion,
      'paymentCommandId': command,
      'receiptCompanion': payload['receiptCompanionId'],
      'receiptCommandId': payload['receiptCommandId'],
      'saleId': payload['saleId'],
      'amountMinor': payload['amountMinor'],
      'currency': payload['currency'],
      'reference': reference,
      'outcome': 'succeeded',
    });
    return {
      'paymentEvidence': message,
      'paymentSignature': await identity.sign(message),
    };
  }

  bool receiptCompanionExists(String id) => (_trust['equipment'] as List? ?? [])
      .any((item) => item['kind'] == 'ecr' && item['companion_id'] == id);

  Map<String, dynamic> verifySaleAuthorization(
    Map<String, dynamic> proof,
    Map<String, dynamic> payload, {
    required bool fiscalReceipt,
  }) {
    final receiptOwner = fiscalReceipt
        ? companion
        : payload['receiptCompanionId'];
    final owner = (_trust['equipment'] as List? ?? [])
        .where(
          (item) =>
              item['kind'] == 'ecr' && item['companion_id'] == receiptOwner,
        )
        .firstOrNull;
    if (owner == null ||
        payload['operatorId'] is! String ||
        payload['posId'] is! String ||
        payload['saleId'] is! String ||
        (fiscalReceipt ? payload['totalMinor'] : payload['amountMinor'])
            is! int ||
        payload['currency'] is! String) {
      throw const FormatException('Trusted sale authorization required');
    }
    return verifySaleAdmission(
      proof: proof,
      org: org,
      location: location,
      receiptCompanion: receiptOwner as String,
      saleId: payload['saleId'],
      operatorId: payload['operatorId'],
      posId: payload['posId'],
      amountMinor: fiscalReceipt
          ? (payload['paymentMethod'] == 'card'
                ? receiptCardAmount(payload)
                : payload['totalMinor'])
          : payload['amountMinor'],
      currency: payload['currency'],
      now: _clock.check(_now()),
      receiptHash: fiscalReceipt ? saleFactsHash(payload) : null,
      verifySignature: (message, signature) => _verifier.verifySignature(
        Map<String, dynamic>.from(owner['public_jwk']),
        message,
        signature,
      ),
    );
  }

  bool trustedPaymentCompanion(String id) =>
      (_trust['equipment'] as List? ?? []).any(
        (item) => item['kind'] == 'payment' && item['companion_id'] == id,
      );
  String? loyaltyPaymentCode(String host, int port) =>
      (_trust['equipment'] as List? ?? [])
              .where(
                (item) =>
                    item['kind'] == 'ecr' &&
                    item['companion_id'] == companion &&
                    item['host'] == host &&
                    item['port'] == port,
              )
              .firstOrNull?['loyalty_payment_code']
          as String?;
  void verifyReceiptOrigin(String origin, int version, {required bool nonFiscal}) {
    final policy = _trust['fidelity_receipt'];
    if (policy is! Map ||
        policy['origin'] != origin ||
        policy['version'] != version ||
        (nonFiscal && policy['nonfiscal'] != true)) {
      throw ArgumentError(
        'Sincronizează setările Fidelity din ERP înainte de încasare.',
      );
    }
  }

  void verifyFidelity(String token, String id, Map<String, dynamic> payload) {
    final grant = _verifier.verify(
      token,
      kind: 'fidelity',
      now: _clock.check(_now()),
    );
    final coinsAmount = (payload['payments'] as List)
        .where((p) => p['method'] == 'loyalty')
        .fold<int>(0, (sum, p) => sum + (p['amountMinor'] as int));
    if (grant['commandId'] != id ||
        grant['pos'] != payload['posId'] ||
        grant['sub'] != payload['operatorId'] ||
        grant['receiptHash'] != saleFactsHash(payload) ||
        grant['loyaltyMinor'] != coinsAmount) {
      throw const FormatException('Coins approval does not match this receipt');
    }
  }

  void verifyRecordedPaymentRejection(
    Map<String, dynamic> proof,
    Map<String, dynamic> admission,
  ) {
    final owner = (_trust['equipment'] as List? ?? [])
        .where(
          (item) =>
              item['kind'] == 'payment' &&
              item['companion_id'] == admission['paymentCompanion'],
        )
        .firstOrNull;
    if (owner == null) throw const FormatException('Trusted terminal required');
    verifyPaymentRejection(
      proof: proof,
      admission: admission,
      verifySignature: (message, signature) => _verifier.verifySignature(
        Map<String, dynamic>.from(owner['public_jwk']),
        message,
        signature,
      ),
    );
  }

  Map<String, dynamic> verifyPaymentStart(
    Map<String, dynamic> proof,
    Map<String, dynamic> payload,
    String commandId,
    String receiptHash,
  ) {
    final receiptOwner = payload['receiptCompanionId'];
    final owner = (_trust['equipment'] as List? ?? [])
        .where(
          (item) =>
              item['kind'] == 'ecr' && item['companion_id'] == receiptOwner,
        )
        .firstOrNull;
    if (owner == null ||
        receiptOwner is! String ||
        payload['operatorId'] is! String ||
        payload['posId'] is! String ||
        payload['saleId'] is! String ||
        payload['amountMinor'] is! int ||
        payload['currency'] is! String) {
      throw const FormatException(
        'Trusted payment-start authorization required',
      );
    }
    final admission = verifySaleAdmission(
      proof: proof,
      org: org,
      location: location,
      receiptCompanion: receiptOwner,
      saleId: payload['saleId'],
      operatorId: payload['operatorId'],
      posId: payload['posId'],
      amountMinor: payload['amountMinor'],
      currency: payload['currency'],
      receiptHash: receiptHash,
      paymentCommandId: commandId,
      paymentCompanion: companion,
      now: _clock.check(_now()),
      verifySignature: (message, signature) => _verifier.verifySignature(
        Map<String, dynamic>.from(owner['public_jwk']),
        message,
        signature,
      ),
    );
    if (admission['receiptPreflightVersion'] == 1) {
      final endpoint = owner['port'] == 0 ? owner['host'] : "${owner['host']}:${owner['port']}";
      final equipment = admission['equipmentId'];
      final separator = equipment is String ? equipment.indexOf(':') : -1;
      if (separator < 1 || equipment.substring(separator + 1) != endpoint) {
        throw const FormatException('Payment authorization targets a different fiscal connection');
      }
    }
    return admission;
  }

  String verifyPayment(
    String message,
    String signature,
    String receipt,
    Map<String, dynamic> payload,
  ) {
    final value = jsonDecode(message) as Map<String, dynamic>;
    final owner = (_trust['equipment'] as List? ?? [])
        .where(
          (item) =>
              item['kind'] == 'payment' &&
              item['companion_id'] == value['paymentCompanion'],
        )
        .firstOrNull;
    if (owner == null ||
        value['org'] != org ||
        value['location'] != location ||
        value['receiptCompanion'] != companion ||
        value['receiptCommandId'] != receipt ||
        value['saleId'] != payload['saleId'] ||
        value['saleId'] != receipt ||
        value['paymentCommandId'] != payload['paymentCommandId'] ||
        value['amountMinor'] != receiptCardAmount(payload) ||
        value['currency'] != payload['currency'] ||
        value['outcome'] != 'succeeded' ||
        value['reference'] is! String ||
        (value['reference'] as String).isEmpty ||
        !_verifier.verifySignature(
          Map<String, dynamic>.from(owner['public_jwk']),
          message,
          signature,
        )) {
      throw const FormatException('Payment evidence does not match this sale');
    }
    return value['reference'] as String;
  }

  bool erpSettingsGrantCurrent(Map<String, dynamic> grant) {
    final now = _clock.check(_now()).millisecondsSinceEpoch;
    return grant['org'] == org &&
        grant['location'] == location &&
        grant['companion'] == companion &&
        grant['dispatch'] == true &&
        now < (grant['exp'] as int) * 1000 &&
        (_trust['equipment'] as List? ?? []).any(
          (item) =>
              item['kind'] == 'ecr' &&
              item['companion_id'] == companion &&
              item['id'] == grant['equipmentId'] &&
              item['version'] == grant['equipmentVersion'] &&
              (item['port'] == 0
                      ? item['host']
                      : "${item['host']}:${item['port']}") ==
                  grant['equipment'],
        );
  }

  bool settingsGrantCurrent(Map<String, dynamic> verified, DateTime expiry) {
    final peer = (_trust['peers'] as List? ?? [])
        .where((p) => p['pos_id'] == verified['posId'])
        .firstOrNull;
    return expiry.isAfter(_clock.check(_now())) &&
        verified['settingsCredential'] is String &&
        verified['settingsPairVersion'] is int &&
        !_locallyRevoked.contains(verified['posId']) &&
        !(_trust['revoked_credentials'] as List? ?? []).contains(
          verified['settingsCredential'],
        ) &&
        peer != null &&
        peer['revoked'] == false &&
        peer['version'] == verified['settingsPairVersion'];
  }

  bool ownsEquipment(String kind, String host, int port) =>
      (_trust['equipment'] as List? ?? []).any(
        (item) =>
            item['kind'] == kind &&
            item['host'] == host &&
            item['port'] == port &&
            item['companion_id'] == companion,
      );
}
