import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/party_backup.dart';
import 'package:fl_clash/common/mitm_network.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/actions/setup_profile.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/providers/mitm.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../helpers/core_mocks.dart';
import '../helpers/database.dart';
import '../helpers/preferences.dart';

const _selection = PartySelection(
  id: 'synthetic',
  label: 'Synthetic',
  url: '',
  original: 'rules: [MATCH,DIRECT]',
  plan: {
    'dns': {
      'control': true,
      'usePolicy': true,
      'savedPolicy': {'+.example.invalid': '192.0.2.53'},
    },
    'overrides': [],
    'rules': {},
    'routing': {},
  },
  hasJs: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory home;
  setUp(() async {
    await mockPreferences();
    home = Directory.systemTemp.createTempSync('party-restore-network-');
    await useAppPaths(home);
    addTearDown(() => home.deleteSync(recursive: true));
    globalState.packageInfo = PackageInfo(
      appName: 'FlClash',
      packageName: 'com.follow.clash.party',
      version: '0.9.7',
      buildNumber: '2026124018',
    );
  });

  test(
    'confirmed proxy bypass is written only after native validation and profile publication',
    () async {
      final database = useTestDatabase();
      final mocks = coreMocks();
      var reject = true;
      when(
        () => mocks.api.validatePartyConfig(any()),
      ).thenAnswer((_) async => reject ? 'PARTY_TEST_REJECT' : null);
      final container = ProviderContainer(
        overrides: [
          coreHandlerProvider.overrideWithValue(mocks.controller),
          mitmModuleNetworkProvider.overrideWith(
            (ref) async => const MitmNetwork(),
          ),
          vpnRouteAddressProvider.overrideWith(
            (ref) async => const ['0.0.0.0/0'],
          ),
          isDeveloperBuildProvider.overrideWithValue(false),
        ],
      )..listen(configProvider, (_, _) {});
      addTearDown(container.dispose);
      final network = container.read(networkSettingProvider.notifier);
      network.update(
        (state) => state.copyWith(bypassDomain: ['existing.invalid']),
      );
      final action = container.read(backupActionProvider.notifier);
      await expectLater(
        action.importParty(
          [_selection],
          forceDesktopDns: true,
          proxyBypass: ['localhost', '*.synthetic.invalid'],
        ),
        throwsA(isA<PartyBackupException>()),
      );
      expect(container.read(networkSettingProvider).bypassDomain, [
        'existing.invalid',
      ]);
      expect(await database.profilesDao.query().get(), isEmpty);
      reject = false;
      await action.importParty(
        [_selection],
        forceDesktopDns: true,
        proxyBypass: ['localhost', '*.synthetic.invalid'],
      );
      expect(container.read(networkSettingProvider).bypassDomain, [
        'localhost',
        '*.synthetic.invalid',
      ]);
      final vpn = (await container.read(vpnOptionsProvider.future)).effective;
      expect(vpn.systemProxy, isTrue);
      expect(vpn.bypassDomain, ['localhost', '*.synthetic.invalid']);
      expect(vpn.bypassDomain, isNot(contains('control.invalid')));
      final profile = (await database.profilesDao.query().get()).single;
      final script = await File(
        await appPath.getScriptPath('${profile.scriptId}'),
      ).readAsString();
      expect(partyDnsSnapshot(script)?['force'], isTrue);
      expect(
        await File(
          await appPath.getProfilePath('${profile.id}'),
        ).readAsString(),
        _selection.original,
      );
    },
  );

  test(
    'only explicitly forced Party recipe keeps global DNS override from replacing saved DNS',
    () async {
      final mocks = coreMocks();
      final builder = Provider(
        (ref) => SetupProfileBuilder(() => ref, () => mocks.controller),
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final script = Script(
        id: 77,
        label: 'Synthetic',
        lastUpdateTime: DateTime(2026),
      );
      final file = File(await script.path);
      await file.parent.create(recursive: true);
      const inputs = ConfigInputs(
        patchConfig: PatchClashConfig(),
        appendSystemDns: true,
        bypassPrivateRoute: true,
        authentication: AuthenticationProps(),
        tailscale: Tailscale(),
      );
      final state = SetupState(
        profileId: 5,
        profileLastUpdateDate: null,
        profileType: ProfileType.url,
        rules: const [],
        proxyGroups: const [],
        addedRules: const [],
        script: script,
        overrides: const ProfileOverrides(
          dns: Dns(nameserver: ['192.0.2.99']),
          dnsOverrideKeys: {DnsOverrideKey.nameserver},
        ),
      );
      final template = File('assets/data/party_override.js').readAsStringSync();
      await file.writeAsString(_selection.script(template));
      final normal = await container
          .read(builder)
          .recipeOf(setupState: state, inputs: inputs);
      expect(
        normal.patch.any((entry) => entry.path.join('/') == 'dns/nameserver'),
        isTrue,
      );
      await file.writeAsString(
        _selection.script(template, forceDesktopDns: true),
      );
      final forced = await container
          .read(builder)
          .recipeOf(setupState: state, inputs: inputs);
      expect(
        forced.patch.any((entry) => entry.path.join('/') == 'dns/nameserver'),
        isFalse,
      );
      expect(forced.script, await script.path);
    },
  );
}
