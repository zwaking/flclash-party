import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/party_backup.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/dns.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/app_paths.dart';
import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

class _PreviewSetup extends SetupAction {
  _PreviewSetup(this.generated);
  final String? generated;
  final requested = <int>[];

  @override
  Future<String> getPartyProfilePreview(int id) async {
    requested.add(id);
    if (generated == null) {
      throw const PartyBackupException('PARTY_DNS_PREVIEW');
    }
    return generated!;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<({ProviderContainer container, _PreviewSetup setup})> pumpDns(
    WidgetTester tester, {
    String? generated,
    bool imported = true,
  }) async {
    final setup = _PreviewSetup(generated);
    final home = Directory.systemTemp.createTempSync('party-dns-ui-');
    addTearDown(() => home.deleteSync(recursive: true));
    await tester.runAsync(() async {
      await useAppPaths(home);
      if (imported) {
        final file = File(await appPath.getScriptPath('101'));
        await file.parent.create(recursive: true);
        await file.writeAsString(
          '$partyScriptMarker\n'
          'function main(config) {\n'
          '  const plan = {"dns":{"control":true,"usePolicy":true,"force":true,'
          '"savedPolicy":{"+.example.invalid":["192.0.2.53","192.0.2.54"]}}};\n'
          '  return config;\n}',
        );
      }
    });
    final container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(
          () => TestProfiles([
            Profile.normal(label: 'Ordinary subscription').copyWith(id: 2),
            if (imported)
              Profile.normal(
                label: 'Imported subscription',
              ).copyWith(id: 1, scriptId: 101),
          ]),
        ),
        currentProfileIdProvider.overrideWithBuild((_, _) => 1),
        setupActionProvider.overrideWith(() => setup),
      ],
    );
    globalState.container = container;
    addTearDown(container.dispose);
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    container
        .read(viewSizeProvider.notifier)
        .update((_) => const Size(800, 1000));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(locale: Locale('zh'), child: DnsView()),
      ),
    );
    await tester.pumpAndSettle();
    return (container: container, setup: setup);
  }

  Future<void> openPolicy(WidgetTester tester) async {
    final title = find.text('覆盖 DNS 策略');
    expect(title, findsOneWidget);
    await tester.tap(title);
    await tester.pumpAndSettle();
    // Let each asynchronous file operation complete before advancing the frame.
    for (var i = 0; i < 30; i++) {
      if (find.text('Imported subscription').evaluate().isNotEmpty ||
          find.text('还没有成功还原的 Clash Party 订阅。').evaluate().isNotEmpty ||
          find.text('无法预览生成的 DNS 配置。').evaluate().isNotEmpty) {
        break;
      }
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  testWidgets(
    'DNS settings exposes saved and generated subscription policies',
    (tester) async {
      final (:container, :setup) = await pumpDns(
        tester,
        generated: '''
dns:
  enable: true
  nameserver-policy:
    +.example.invalid: [192.0.2.53, 192.0.2.54]
''',
      );
      final previous = container.read(patchClashConfigProvider);
      await openPolicy(tester);
      expect(find.text('Imported subscription'), findsOneWidget);
      expect(find.text('当前订阅'), findsOneWidget);
      expect(find.text('Ordinary subscription'), findsNothing);
      await tester.tap(find.text('Imported subscription'));
      await tester.pumpAndSettle();
      expect(find.text('桌面备份'), findsOneWidget);
      expect(find.text('生成配置（预览）'), findsOneWidget);
      expect(find.text('+.example.invalid'), findsNWidgets(2));
      expect(find.text('192.0.2.53\n192.0.2.54'), findsNWidgets(2));
      expect(setup.requested, [1]);
      expect(container.read(patchClashConfigProvider), previous);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('preview failure keeps saved policies visible', (tester) async {
    final (:container, :setup) = await pumpDns(tester);
    final previous = container.read(patchClashConfigProvider);
    await openPolicy(tester);
    await tester.tap(find.text('Imported subscription'));
    await tester.pumpAndSettle();
    expect(find.text('+.example.invalid'), findsOneWidget);
    expect(find.text('无法预览生成的 DNS 配置。'), findsOneWidget);
    expect(setup.requested, [1]);
    expect(container.read(patchClashConfigProvider), previous);
  });

  testWidgets('ordinary subscriptions are not shown as restored', (
    tester,
  ) async {
    final (:container, :setup) = await pumpDns(tester, imported: false);
    await openPolicy(tester);
    expect(find.text('还没有成功还原的 Clash Party 订阅。'), findsOneWidget);
    expect(setup.requested, isEmpty);
    expect(container.read(patchClashConfigProvider).dnsOverrideKeys, isEmpty);
  });
}
