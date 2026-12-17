import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:chimera_companion/device_setup.dart';
import 'package:chimera_companion/local_bridge.dart';
import 'package:chimera_companion/main.dart';
import 'package:chimera_companion/setup_profile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/still_widget.dart';
import 'tls_fixture.dart';

class _Bridge extends LocalBridge {
  bool only = false;
  bool occupiedPosPort = false;
  int applied = 0;
  @override
  bool get signageOnly => only;
  @override
  bool get signageRunning => only;
  @override
  Future<void> start() async {
    only =
        await const FlutterSecureStorage().read(key: companionRuntimeModeKey) ==
        'signageOnly';
    if (!only && occupiedPosPort) {
      throw const SocketException('Fixture POS port occupied');
    }
  }

  @override
  Future<void> applySavedMode() async {
    applied++;
    await start();
  }

  @override
  Future<void> maintainConnectivity() async {}
  @override
  Future<void> refresh() async {}
}

void main() {
  const storage = FlutterSecureStorage();
  final pairing = jsonEncode({
    'device_id': 'fixture-device',
    'location_id': 'fixture-location',
    'erp_url': 'https://erp.example',
    'token': 'fixture',
  });
  final profile = jsonEncode({
    'version': 2,
    'profile': 'custom',
    'audience': 'custom',
    'devices': <int>[],
  });
  final hardware = jsonEncode({'vivaEnabled': 'false'});
  Future<void> capture(WidgetTester tester, String name) async {
    if (!const bool.fromEnvironment('CAPTURE_SIGNAGE_MODE')) return;
    await tester.runAsync(() async {
      final image = await tester
          .renderObject<RenderRepaintBoundary>(
            find.byType(RepaintBoundary).first,
          )
          .toImage();
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(
        '.quality-receipts/signage-role-$name.png',
      ).writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  }

  Future<void> tapChoice(WidgetTester tester, Finder choice) async {
    final list = find
        .byWidgetPredicate((w) => w is ListView && w.controller != null)
        .last;
    for (var i = 0; i < 10 && choice.hitTestable().evaluate().isEmpty; i++) {
      await tester.drag(list, const Offset(0, -180));
      await tester.pumpAndSettle();
    }
    expect(choice.hitTestable(), findsOneWidget);
    await tester.tap(choice.hitTestable());
    await tester.pumpAndSettle();
  }

  setUpAll(() async {
    if (!const bool.fromEnvironment('CAPTURE_SIGNAGE_MODE')) return;
    final font = FontLoader('packages/forui/Inter')
      ..addFont(rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'));
    await font.load();
    final icons = FontLoader('MaterialIcons')
      ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
  });

  testWidgets(
    'a saved POS certificate restores standard mode and the original empty equipment list',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({
        'setup_complete_v2': 'true',
        'erp_pairing_v1': pairing,
        'setup_profile_v1': profile,
        'local_hardware_v1': hardware,
        companionRuntimeModeKey: 'signageOnly',
      });
      final directory = await tester.runAsync(() async {
        final tls = await TlsFixture.create();
        final support = await Directory.systemTemp.createTemp(
          'signage-mode-ui-',
        );
        await tls.directory.rename('${support.path}/local-tls');
        return support;
      });
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => directory!.path,
      );
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await directory!.delete(recursive: true);
      });
      final bridge = _Bridge();
      await pumpStillWidget(tester, CompanionApp(bridge: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Mai multe'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Configurare'));
      await tester.pumpAndSettle();
      final custom = find.text('Personalizat');
      await tapChoice(tester, custom);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Reia configurația salvată'));
        for (var i = 0; i < 80; i++) {
          if (await storage.read(key: companionRuntimeModeKey) == 'standard') {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      });
      await tester.pumpAndSettle();
      expect(await storage.read(key: companionRuntimeModeKey), 'standard');
      expect(await storage.read(key: 'setup_profile_v1'), profile);
      expect(await storage.read(key: 'local_hardware_v1'), hardware);
      expect(bridge.applied, 1);
      expect(find.text('Casa de marcat'), findsOneWidget);
      await pumpStillWidget(tester, const SizedBox());
    },
  );
  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    testWidgets(
      'enrolled operator selects signage and returns to their saved profile at $size',
      (tester) async {
        FlutterSecureStorage.setMockInitialValues({
          'setup_complete_v2': 'true',
          'erp_pairing_v1': pairing,
          'setup_profile_v1': profile,
          'local_hardware_v1': hardware,
        });
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final bridge = _Bridge()..occupiedPosPort = true;
        await pumpStillWidget(tester, CompanionApp(bridge: bridge));
        await tester.pumpAndSettle();
        Future<void> settings() async {
          await tester.tap(find.byTooltip('Mai multe'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Configurare'));
          await tester.pumpAndSettle();
        }

        await settings();
        final choice = find.text('Doar afișaj digital');
        await tapChoice(tester, choice);
        await tester.pumpAndSettle();
        expect(await storage.read(key: companionRuntimeModeKey), isNull);
        final choices = find
            .byWidgetPredicate((w) => w is ListView && w.controller != null)
            .last;
        await tester.drag(choices, const Offset(0, -230));
        await tester.pumpAndSettle();
        await capture(tester, 'choice-${size.width.toInt()}');
        final activate = find.widgetWithText(
          FilledButton,
          'Activează afișajul digital',
        );
        Focus.of(
          tester.element(find.text('Activează afișajul digital')),
        ).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(activate, findsNothing);
        expect(bridge.applied, 1);
        expect(await storage.read(key: companionRuntimeModeKey), 'signageOnly');
        expect(find.text('Casa de marcat'), findsNothing);
        expect(find.text('Serviciul de afișaj este pornit.'), findsOneWidget);
        await capture(tester, 'home-${size.width.toInt()}');
        await settings();
        await tapChoice(tester, find.text('Personalizat'));
        await tester.pumpAndSettle();
        // This fixture has no POS TLS bundle. Returning to POS requires its normal commissioning.
        await tester.runAsync(() async {
          await tester.tap(find.text('Reia configurația salvată'));
          for (
            var i = 0;
            i < 80 && await storage.read(key: 'setup_step_v3') != '8';
            i++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        });
        await tester.pumpAndSettle();
        expect(await storage.read(key: 'setup_step_v3'), '8');
        expect(find.text('Alege echipamentele'), findsWidgets);
        expect(await storage.read(key: companionRuntimeModeKey), 'signageOnly');
        expect(await storage.read(key: 'erp_pairing_v1'), pairing);
        expect(await storage.read(key: 'local_hardware_v1'), hardware);
        final saved = jsonDecode(
          (await storage.read(key: 'setup_profile_v1'))!,
        );
        expect(saved['devices'], isEmpty);
        expect(tester.takeException(), isNull);
        await pumpStillWidget(tester, const SizedBox());
      },
    );
  }
  testWidgets(
    'newly paired device completes signage commissioning without a POS certificate',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({'erp_pairing_v1': pairing});
      final bridge = _Bridge();
      await pumpStillWidget(tester, CompanionApp(bridge: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continuă'));
      await tester.pumpAndSettle();
      final choice = find.text('Doar afișaj digital');
      await tapChoice(tester, choice);
      await tester.pump();
      await tester.tap(find.text('Activează afișajul digital'));
      await tester.pumpAndSettle();
      expect(await storage.read(key: 'setup_complete_v2'), 'true');
      expect(await storage.read(key: 'setup_profile_v1'), isNull);
      expect(await storage.read(key: 'local_hardware_v1'), isNull);
      expect(find.text('Serviciul de afișaj este pornit.'), findsOneWidget);
      await pumpStillWidget(tester, const SizedBox());
    },
  );
  testWidgets(
    'missing enrollment keeps role selection editable and displays its error',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      await pumpStillWidget(
        tester,
        const CompanionApp(home: DeviceSetupPage(initialStep: 5)),
      );
      await tester.pumpAndSettle();
      final choice = find.text('Doar afișaj digital');
      await tapChoice(tester, choice);
      await tester.pump();
      await tester.tap(find.text('Activează afișajul digital'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Asociază dispozitivul'), findsOneWidget);
      expect(await storage.read(key: companionRuntimeModeKey), isNull);
      await pumpStillWidget(tester, const SizedBox());
    },
  );
}
