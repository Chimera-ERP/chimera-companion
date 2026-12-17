import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'tls_fixture.dart';
import 'package:chimera_companion/local_bridge.dart';
import 'package:chimera_companion/setup_profile.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storage = FlutterSecureStorage();
  const lifecycle = MethodChannel('chimera/lifecycle');
  const identity = MethodChannel('chimera/identity');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late List<MethodCall> foreground;
  late List<String> requests;
  late LocalBridge bridge;
  late bool offline;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('chimera-signage-mode-');
    messenger.setMockMethodCallHandler(paths, (_) async => directory.path);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final claims = base64UrlEncode(
      utf8.encode(jsonEncode({'org': 'test-org'})),
    );
    FlutterSecureStorage.setMockInitialValues({
      companionRuntimeModeKey: 'signageOnly',
      'erp_pairing_v1': jsonEncode({
        'token': 'e30.$claims.sig',
        'device_id': 'phone',
        'location_id': 'venue',
        'location_name': 'Locație de probă',
        'erp_url': 'https://erp.example.test',
      }),
      'local_hardware_v1': jsonEncode({'host': '192.168.10.77'}),
      'setup_profile_v1': jsonEncode({'profile': 'pos', 'devices': []}),
    });
    foreground = [];
    messenger.setMockMethodCallHandler(lifecycle, (call) async {
      foreground.add(call);
      return true;
    });
    messenger.setMockMethodCallHandler(identity, (call) async {
      expect(call.method, 'publicKey');
      return {'kty': 'EC'};
    });
    requests = [];
    offline = false;
    bridge = LocalBridge(
      deviceFactory: (_) => throw TestFailure('Fiscal adapter accessed'),
      signagePost: (path, body) async {
        requests.add(path);
        if (offline) throw const SocketException('offline');
        if (path == '/api/devices/companion/offline/identity') {
          expect(body, {
            'public_jwk': {'kty': 'EC'},
          });
          return {};
        }
        expect(path, '/api/signage/companion/config');
        return {'binding': null};
      },
    );
  });
  tearDown(() async {
    await bridge.close();
    messenger.setMockMethodCallHandler(lifecycle, null);
    messenger.setMockMethodCallHandler(identity, null);
    messenger.setMockMethodCallHandler(paths, null);
    debugDefaultTargetPlatformOverride = null;
    await directory.delete(recursive: true);
  });

  test(
    'signage-only starts without local TLS, registers its own identity and never opens or executes POS work',
    () async {
      await Future.wait([bridge.start(), bridge.start()]);
      await bridge.refresh();
      await bridge.pollErpCommands();
      await bridge.maintainConnectivity();
      expect((await bridge.run('status', 'test', {}))['outcome'], 'rejected');
      expect(
        (await bridge.run('zReport', 'test', {
          'confirmCloseDay': true,
        }))['outcome'],
        'rejected',
      );
      expect(
        bridge.runProductionPrint('x', {}, 'https://example.test'),
        throwsFormatException,
      );
      expect(bridge.port, isNull);
      expect(bridge.localUrls, isEmpty);
      expect(bridge.posActive, isFalse);
      expect(bridge.erpConnected, isTrue);
      expect(bridge.signageRunning, isTrue);
      expect(bridge.location, 'Locație de probă');
      expect(requests, [
        '/api/devices/companion/offline/identity',
        '/api/signage/companion/config',
      ]);
      expect(foreground.single.method, 'start');
      expect(foreground.single.arguments, {'signageOnly': true});
      expect(await directory.list().isEmpty, isTrue);
      await bridge.close();
      expect(foreground.last.method, 'stop');
      expect(bridge.signageRunning, isFalse);
    },
  );

  test(
    'offline startup stays in foreground and retries identity before signage',
    () async {
      offline = true;
      final pairing =
          jsonDecode((await storage.read(key: 'erp_pairing_v1'))!)
              as Map<String, dynamic>;
      pairing.remove('location_name');
      await storage.write(key: 'erp_pairing_v1', value: jsonEncode(pairing));
      await bridge.start();
      await bridge.refresh();
      expect(bridge.location, 'Locație asociată');
      expect(bridge.signageRunning, isTrue);
      expect(bridge.erpConnected, isFalse);
      offline = false;
      await bridge.refresh();
      expect(bridge.erpConnected, isTrue);
      expect(requests.last, '/api/signage/companion/config');
      expect(foreground.length, 1);
    },
  );

  test(
    'switching back stops the service and restores the standard TLS requirement even for zero peripherals',
    () async {
      await bridge.start();
      await bridge.refresh();
      await storage.write(key: companionRuntimeModeKey, value: 'standard');
      await expectLater(
        bridge.applySavedMode(),
        throwsA(isA<FileSystemException>()),
      );
      expect(bridge.signageOnly, isFalse);
      expect(bridge.signageRunning, isFalse);
      expect(foreground.last.method, 'stop');
      expect(await storage.read(key: 'local_hardware_v1'), isNotNull);
      await storage.delete(key: companionRuntimeModeKey);
      await expectLater(bridge.start(), throwsA(isA<FileSystemException>()));
      expect(bridge.signageOnly, isFalse);
      await storage.write(key: companionRuntimeModeKey, value: 'signageOnly');
      await bridge.applySavedMode();
      await bridge.refresh();
      expect(bridge.signageRunning, isTrue);
      expect(foreground.map((event) => event.method), [
        'start',
        'stop',
        'start',
      ]);
    },
  );

  test(
    'the legacy POS retains its port when a failed standard startup overlaps switching to signage',
    () async {
      final legacy = await ServerSocket.bind(InternetAddress.anyIPv4, 8765);
      legacy.listen((socket) => socket.destroy());
      addTearDown(legacy.close);
      final tls = await TlsFixture.create();
      await tls.directory.rename('${directory.path}/local-tls');
      const customer = MethodChannel('chimera/customer-display');
      final reachedStandardStartup = Completer<void>();
      final proceed = Completer<void>();
      messenger.setMockMethodCallHandler(customer, (call) async {
        expect(call.method, 'bundle');
        reachedStandardStartup.complete();
        await proceed.future;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(customer, null));
      messenger.setMockMethodCallHandler(identity, (call) async {
        if (call.method == 'sign') {
          throw const SocketException('No test network');
        }
        return {'kty': 'EC'};
      });
      await storage.write(key: companionRuntimeModeKey, value: 'standard');
      final failure = expectLater(
        bridge.start(),
        throwsA(isA<SocketException>()),
      );
      await Future.any([
        reachedStandardStartup.future,
        failure.then(
          (_) => throw StateError('POS stopped before bundle restore'),
        ),
      ]).timeout(const Duration(seconds: 3));
      await storage.write(key: companionRuntimeModeKey, value: 'signageOnly');
      final changed = bridge.applySavedMode();
      proceed.complete();
      await failure.timeout(
        const Duration(seconds: 3),
        onTimeout: () => throw StateError('POS start did not exit'),
      );
      await changed.timeout(
        const Duration(seconds: 3),
        onTimeout: () => throw StateError('Role change did not exit'),
      );
      await bridge.refresh();
      expect(bridge.signageRunning, isTrue);
      expect(bridge.port, isNull);
      expect(legacy.port, 8765);
      expect(foreground.single.arguments, {'signageOnly': true});
      expect(requests, [
        '/api/devices/companion/offline/identity',
        '/api/signage/companion/config',
      ]);
    },
  );

  test('incomplete enrollment cannot start the Android service', () async {
    await storage.delete(key: 'erp_pairing_v1');
    await expectLater(bridge.start(), throwsStateError);
    expect(foreground, isEmpty);
    expect(requests, isEmpty);
  });
}
