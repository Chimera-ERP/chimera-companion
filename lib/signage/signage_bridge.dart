import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 's4_publication.dart';
import 's4_receiver.dart';

/// ERP has retired this request or removed its commissioning binding.
class SignageReceiptRetired implements Exception {
  const SignageReceiptRetired();
}

typedef SignagePost =
    Future<Map<String, dynamic>> Function(
      String path,
      Map<String, Object?> payload,
    );
typedef S4Publish =
    Future<void> Function({
      required String host,
      required String expectedWiredMac,
      required int mdcId,
      required S4LayoutOrientation layoutOrientation,
      required String operatorPin,
      required Uri playerUrl,
      required bool tls,
      required Future<void> Function() beforeTransfer,
    });
typedef S4Check =
    Future<String> Function({
      required String host,
      required String expectedWiredMac,
      required int mdcId,
      required bool tls,
    });

/// Runs within the enrolled Companion foreground service. The ERP selects the
/// location and physical displays from the authenticated device identity.
class SignageBridge {
  SignageBridge({
    required this.location,
    required this.directory,
    required this.post,
    S4Receiver? receiver,
    this.publish = publishS4Player,
    this.check = checkS4Player,
    this.now = DateTime.now,
  }) : receiver = receiver ?? S4Receiver();

  final String location;
  final Directory directory;
  final SignagePost post;
  final S4Receiver receiver;
  final S4Publish publish;
  final S4Check check;
  final DateTime Function() now;
  static const _api = '/api/signage/companion';
  static final _id = RegExp(
    r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  static final _mac = RegExp(
    r'^([0-9a-f]{2}:){5}[0-9a-f]{2}$',
    caseSensitive: false,
  );
  static const _hardwareStates = {
    'display-busy',
    'display-blocked',
    'display-unreachable',
    'display-identity-mismatch',
  };
  Future<void>? _running;
  bool _closed = false;
  DateTime _nextConfig = DateTime.fromMillisecondsSinceEpoch(0);
  Map<String, dynamic>? _binding;
  Map<String, Map<String, dynamic>> _displays = {};
  Future<void> tick() =>
      _running ??= _tick().whenComplete(() => _running = null);

  S4LayoutOrientation? _orientation(Map<String, dynamic> display) {
    if (!display.containsKey('layoutOrientation')) {
      return S4LayoutOrientation.landscape;
    }
    return switch (display['layoutOrientation']) {
      'landscape' => S4LayoutOrientation.landscape,
      'portrait' => S4LayoutOrientation.portrait,
      _ => null,
    };
  }

  Future<void> _configure() async {
    final config = await post('$_api/config', {});
    if (_closed) return;
    if (!config.containsKey('binding')) {
      throw const FormatException('Missing signage binding');
    }
    final value = config['binding'] as Map<String, dynamic>?;
    if (value == null) {
      await _disable();
      _nextConfig = DateTime.now().add(const Duration(minutes: 5));
      return;
    }
    final entries = (value['displays'] as List).cast<Map<String, dynamic>>();
    final displays = <String, Map<String, dynamic>>{};
    final peers = <InternetAddress>{};
    final player = Uri.parse(value['playerUrl'] as String);
    if (value['locationId'] != location ||
        value['installationId'] is! String ||
        entries.isEmpty ||
        player.scheme != 'https' ||
        player.host.isEmpty ||
        player.authority.contains('@') ||
        player.hasFragment) {
      throw const FormatException('Invalid signage binding');
    }
    for (final d in entries) {
      final id = d['nativeId'] as String;
      final ip = InternetAddress.tryParse(d['displayIp'] as String);
      final mdcId = d.containsKey('mdcId') ? d['mdcId'] : 0;
      final orientation = _orientation(d);
      if (orientation == null ||
          mdcId is! int ||
          mdcId < 0 ||
          mdcId > 224 ||
          id.isEmpty ||
          displays.containsKey(id) ||
          !_mac.hasMatch(d['displayMac'] as String) ||
          ip == null ||
          !peers.add(ip) ||
          d['tls'] is! bool) {
        throw const FormatException('Invalid display binding');
      }
      displays[id] = {...d, 'mdcId': mdcId, 'layoutOrientation': orientation};
    }
    final address = InternetAddress.tryParse(
      value['receiverAddress'] as String,
    );
    final port = value['receiverPort'] as int;
    if (address == null || port < 1 || port > 65535) {
      throw const FormatException('Invalid receiver address');
    }
    await receiver.configure(
      bindAddress: address,
      port: port,
      allowedPeers: peers,
      locationOrigin: Uri.parse(value['receiverOrigin'] as String),
    );
    _binding = value;
    _displays = displays;
    _nextConfig = DateTime.now().add(const Duration(seconds: 45));
  }

  Future<void> _disable() async {
    _binding = null;
    _displays = {};
    await receiver.stop();
  }

  Future<void> _tick() async {
    if (_closed) return;
    if (!DateTime.now().isBefore(_nextConfig)) {
      try {
        await _configure();
      } catch (_) {
        await _disable();
        _nextConfig = DateTime.now().add(const Duration(minutes: 1));
        rethrow;
      }
    }
    final config = _binding;
    if (_closed || config == null) return;
    await directory.create(recursive: true);
    // A reply lost after transfer is retried as a receipt only.
    await _flush();
    final ready = <Map<String, String>>[];
    final devices = _displays.values.toList();
    for (var i = 0; i < devices.length; i += 4) {
      if (_closed) return;
      ready.addAll(
        await Future.wait(
          devices.skip(i).take(4).map((d) async {
            final state = await check(
              host: d['displayIp'],
              expectedWiredMac: d['displayMac'],
              mdcId: d['mdcId'],
              tls: d['tls'],
            );
            return {'nativeId': d['nativeId'] as String, 'state': state};
          }),
        ),
      );
    }
    if (_closed) return;
    final result = await post('$_api/pull', {'readiness': ready});
    final job = result['publication'] as Map<String, dynamic>?;
    if (job == null || _closed) return;
    final id = job['requestId'] as String;
    if (!_id.hasMatch(id)) {
      throw const FormatException('Invalid publication ID');
    }
    final pending = File('${directory.path}/$id.pending');
    final done = File('${directory.path}/$id.done');
    if (await done.exists()) {
      await _report(id, await done.readAsString());
      return;
    }
    // Exclusive creation reserves this ID across crashes before any hardware I/O.
    await pending.create(exclusive: true);
    final d = _displays[job['nativeId']];
    final deadline = DateTime.tryParse(job['validUntil'] as String? ?? '');
    var status = 'uncertain';
    if (d == null ||
        job['locationId'] != location ||
        job['installationId'] != config['installationId'] ||
        job['displayIp'] != d['displayIp'] ||
        job['displayMac'] != d['displayMac'] ||
        job['tls'] != d['tls'] ||
        _orientation(job) != d['layoutOrientation'] ||
        job['playerUrl'] != config['playerUrl']) {
      status = 'display-identity-mismatch';
    } else if (deadline == null || !now().isBefore(deadline)) {
      status = 'display-blocked';
    } else {
      try {
        await publish(
          host: d['displayIp'],
          expectedWiredMac: d['displayMac'],
          mdcId: d['mdcId'],
          layoutOrientation: d['layoutOrientation'],
          operatorPin: job['pin'] as String,
          playerUrl: Uri.parse(config['playerUrl']),
          tls: d['tls'],
          beforeTransfer: () async {
            if (_closed || !now().isBefore(deadline)) {
              throw const S4PublicationException('display-blocked');
            }
          },
        );
        status = 'sent';
      } on S4PublicationException catch (e) {
        if (!e.uncertain) {
          if (_hardwareStates.contains(e.code)) status = e.code;
          if (e.code == 'authentication-failed' || e.code == 'invalid-pin') {
            status = 'display-blocked';
          }
        }
      } catch (_) {
        // An interrupted session cannot be safely dispatched a second time.
      }
    }
    final temp = File('${pending.path}.new');
    await temp.writeAsString(status, flush: true);
    await temp.rename(pending.path);
    await _finish(pending, id);
  }

  Future<void> _report(String id, String status) async {
    try {
      await post('$_api/publications/$id/complete', {'status': status});
    } on SignageReceiptRetired {
      // Retain the local outcome as a dispatch guard after venue reconfiguration.
    }
  }

  Future<void> _finish(File pending, String id) async {
    var status = await pending.readAsString();
    if (status != 'sent' && !_hardwareStates.contains(status)) {
      status = 'uncertain';
    }
    await _report(id, status);
    if (status == 'uncertain') await pending.writeAsString(status, flush: true);
    await pending.rename('${directory.path}/$id.done');
  }

  Future<void> _flush() async {
    await for (final f in directory.list(followLinks: false)) {
      if (f is! File || !f.path.endsWith('.pending')) continue;
      final id = f.uri.pathSegments.last.split('.').first;
      if (_id.hasMatch(id)) await _finish(f, id);
    }
  }

  Future<void> close() async {
    _closed = true;
    try {
      await _running;
    } finally {
      await _disable();
    }
  }

  static Directory journal(
    Directory base,
    String org,
    String location,
    String device,
  ) {
    final scope = sha256.convert(
      utf8.encode(jsonEncode([org, location, device])),
    );
    return Directory('${base.path}/signage/$scope');
  }
}
