import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/party_backup.dart';
import 'package:fl_clash/common/party_dav.dart';
import 'package:fl_clash/common/party_dav_store.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/models/profile.dart';
import 'package:fl_clash/pages/editor.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class PartyRestoreView extends ConsumerStatefulWidget {
  const PartyRestoreView({super.key});

  @override
  ConsumerState<PartyRestoreView> createState() => _PartyRestoreViewState();
}

class _PartyRestoreViewState extends ConsumerState<PartyRestoreView> {
  bool _busy = false;

  String _failureMessage(String reason) {
    final l = context.appLocalizations;
    final status =
        int.tryParse(reason.replaceFirst('PARTY_DAV_HTTP_', '')) ?? 0;
    final detail = switch (status) {
      401 || 403 => l.partyDavAuthFailed,
      404 => l.partyDavNotFound,
      405 || 501 => l.partyDavMethod,
      >= 300 && < 400 => l.partyDavRedirect,
      >= 400 => l.partyDavServer,
      _ => switch (reason) {
        'PARTY_DAV_TIMEOUT' => l.partyDavTimeout,
        'PARTY_DAV_TLS' => l.partyDavTls,
        'PARTY_DAV_NETWORK' => l.partyDavNetwork,
        'PARTY_DAV_PROTOCOL' || 'PARTY_DAV_XML' => l.partyDavResponse,
        'PARTY_DAV_SIZE' || 'PARTY_DAV_ENTRIES' => l.partyDavLimit,
        'PARTY_DAV_LIST' || 'PARTY_DAV_DOWNLOAD' => l.partyDavServer,
        _ => l.partyFailed,
      },
    };
    final field = switch (reason) {
      final code
          when code.startsWith('PARTY_CONCORD_GLOBAL_FINGERPRINT_INVALID') =>
        'global-client-fingerprint',
      final code when code.startsWith('PARTY_CONCORD_LGBM_AUTO_UPDATE') =>
        'lgbm-auto-update',
      final code when code.startsWith('PARTY_CONCORD_LGBM_URL') => 'lgbm-url',
      final code when code.startsWith('PARTY_CONCORD_ANDROID_DNS') =>
        'clash-for-android.append-system-dns',
      final code when code.startsWith('PARTY_CONCORD_ANDROID_UNSUPPORTED') =>
        'clash-for-android',
      final code when code.startsWith('PARTY_CONCORD_IPTABLES') =>
        'iptables.enable',
      _ => '',
    };
    return field.isEmpty
        ? '$detail\n$reason'
        : '$detail\n${l.partyCompatibilityUnsupported}: $field\n$reason';
  }

  Future<void> _run(Future<void> Function() fn) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await fn();
    } on PartyBackupException catch (error) {
      if (!mounted) return;
      await dialogs.showAlert(
        title: context.appLocalizations.partyRestore,
        message: TextSpan(text: _failureMessage(error.reason)),
      );
    } catch (_) {
      if (mounted) {
        await dialogs.showAlert(
          title: context.appLocalizations.partyRestore,
          message: TextSpan(text: context.appLocalizations.partyFailed),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<T?> _choose<T>(String title, List<(T, String)> items) =>
      dialogs.showCommonDialog<T>(
        child: AlertDialog(
          title: title,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 360),
            child: Builder(
              builder: (dialogContext) => ListView(
                shrinkWrap: true,
                children: [
                  for (final (value, label) in items)
                    ListItem(
                      title: Text(
                        label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => Navigator.of(dialogContext).pop(value),
                    ),
                ],
              ),
            ),
          ),
        ),
      );

  Future<void> _restoreFile(String path) async {
    final backup = await Isolate.run(() => PartyBackup.read(path));
    if (!mounted) return;
    final names = backup.names.entries.toList();
    final l = context.appLocalizations;
    final select = await _choose<List<String>>(l.partyChoose, [
      if (names.length > 1 && names.length <= 20)
        (names.map((e) => e.key).toList(), l.partyAll),
      for (final e in names)
        (
          [e.key],
          e.key == backup.currentId
              ? '${e.value} (${l.partyCurrent})'
              : e.value,
        ),
    ]);
    if (select == null || !mounted) return;
    final selected = await Isolate.run(
      () => [for (final id in select) backup.select(id)],
    );
    if (!mounted) return;
    final hasJs = selected.any((s) => s.hasJs);
    final http = selected.any((s) => s.url.startsWith('http:'));
    final confirmed = await dialogs.showMessage(
      title: l.partyRestore,
      message: TextSpan(
        text: [
          l.partyConfirm,
          if (hasJs) l.partyScripts,
          if (http) l.partyHttpSubscription,
        ].join('\n\n'),
      ),
      confirmText: l.restore,
    );
    if (confirmed != true || !mounted) return;
    final dns = selected.first.plan['dns'];
    final forceDesktopDns =
        dns != null &&
        await dialogs.showMessage(
              title: l.partyRestore,
              message: TextSpan(text: l.partyDnsForceConfirm),
              confirmText: l.partyContinue,
            ) ==
            true;
    if (!mounted) return;
    List<String>? proxyBypass;
    final bypass = selected.first.plan['proxyBypass'];
    if (bypass is Map) {
      final saved = (bypass['saved'] as List).cast<String>();
      final compatible = (bypass['compatible'] as List).cast<String>();
      final unsupported = (bypass['unsupported'] as List).cast<String>();
      final accepted = await dialogs.showMessage(
        title: l.bypassDomain,
        message: TextSpan(
          text: [
            l.partyProxyBypassConfirm,
            if (unsupported.isNotEmpty) l.partyProxyBypassUnsupported,
            '${l.partyProxyBypassSaved}: ${saved.length}',
            '${l.partyProxyBypassApplied}: ${compatible.length}',
            if (unsupported.isNotEmpty) unsupported.join('\n'),
          ].join('\n\n'),
        ),
        confirmText: l.restore,
      );
      if (!mounted) return;
      if (accepted == true) proxyBypass = compatible;
    }
    final imported = await _importWithCompatibilityReview(
      selected,
      forceDesktopDns: forceDesktopDns,
      proxyBypass: proxyBypass,
    );
    if (imported && mounted) {
      await dialogs.showAlert(
        title: l.partyRestore,
        message: TextSpan(text: l.partySuccess),
      );
    }
  }

  Future<bool> _importWithCompatibilityReview(
    List<PartySelection> selected, {
    required bool forceDesktopDns,
    required List<String>? proxyBypass,
  }) async {
    final approved = <String>{};
    while (mounted) {
      try {
        await ref
            .read(backupActionProvider.notifier)
            .importParty(
              selected,
              approvedIgnoredFields: approved,
              forceDesktopDns: forceDesktopDns,
              proxyBypass: proxyBypass,
            );
        return true;
      } on PartyBackupException catch (error) {
        if (!mounted) return false;
        final l = context.appLocalizations;
        final (field, message) = switch (error.reason) {
          final reason
              when reason.startsWith(
                'PARTY_CONCORD_GLOBAL_FINGERPRINT_PROFILE_',
              ) =>
            ('global-client-fingerprint', l.partyCompatibilityFingerprint),
          final reason
              when reason.startsWith(
                'PARTY_CONCORD_ANDROID_METADATA_PROFILE_',
              ) =>
            ('clash-for-android', l.partyCompatibilityAndroid),
          _ => ('', ''),
        };
        if (field.isEmpty || approved.contains(field)) rethrow;
        final accepted = await dialogs.showMessage(
          title: l.partyRestore,
          message: TextSpan(text: '$message\n\n${l.partyCompatibilityConfirm}'),
          confirmText: l.partyContinue,
        );
        if (accepted != true || !mounted) return false;
        approved.add(field);
      }
    }
    return false;
  }

  Future<void> _local() => _run(() async {
    final file = await picker.pickerFile();
    if (file?.path case final String path) await _restoreFile(path);
  });

  Future<void> _webdav() => _run(() async {
    PartyDavAccount? stored;
    try {
      stored = await readPartyDav();
    } catch (_) {
      if (!mounted) return;
      await dialogs.showAlert(
        title: context.appLocalizations.partyRestore,
        message: TextSpan(
          text: context.appLocalizations.partySecureUnavailable,
        ),
      );
    }
    if (!mounted) return;
    final account = await showFormSheet<PartyDavAccount>(
      context: context,
      builder: (_) => _PartyDavForm(initial: stored),
    );
    if (account == null || !mounted) return;
    final l = context.appLocalizations;
    if (account.needsHttpConsent &&
        await dialogs.showMessage(
              title: l.partyHttpTitle,
              message: TextSpan(text: l.partyHttpWarning),
              confirmText: l.partyContinue,
            ) !=
            true) {
      return;
    }
    if (!mounted) return;
    final allowed = await ref
        .read(systemActionProvider.notifier)
        .requestLocalNetworkPermission();
    if (!allowed || !mounted) return;
    final dav = PartyDav(account, allowHttp: true);
    final names = await dav.list();
    if (!mounted) return;
    if (names.isEmpty) {
      await dialogs.showAlert(
        title: l.partyRestore,
        message: TextSpan(text: l.partyNoBackups),
      );
      return;
    }
    final selected = await _choose<String>(l.partyChooseBackup, [
      for (final n in names) (n, n),
    ]);
    if (selected == null || !mounted) return;
    final staging = Directory(await appPath.tempFilePath);
    await staging.create(recursive: true);
    try {
      final target = File('${staging.path}/party.zip');
      await dav.download(selected, target);
      if (mounted) await _restoreFile(target.path);
    } finally {
      await staging.delete(recursive: true);
    }
  });

  Future<void> _viewDns() => _run(() async {
    final profiles = ref.read(profilesProvider);
    final items = <(Profile, String)>[];
    for (final profile in profiles) {
      final id = profile.scriptId;
      if (id == null) continue;
      final file = File(await appPath.getScriptPath('$id'));
      if (!await file.exists() || await file.length() > partyMaxConfig) {
        continue;
      }
      final text = await file.readAsString();
      if (text.startsWith('$partyScriptMarker\n')) {
        items.add((profile, profile.realLabel));
      }
    }
    if (!mounted) return;
    final l = context.appLocalizations;
    if (items.isEmpty) {
      await dialogs.showAlert(
        title: l.partyDnsView,
        message: TextSpan(text: l.partyNoProfiles),
      );
      return;
    }
    final profile = await _choose<Profile>(l.partyChoose, items);
    if (profile == null || !mounted) return;
    final document = await ref
        .read(setupActionProvider.notifier)
        .getPartyProfilePreview(profile.id);
    final generated = partyYaml(document, only: {'dns', 'hosts'});
    final file = File(await appPath.getScriptPath('${profile.scriptId}'));
    final plan = partyPlanSnapshot(await file.readAsString());
    final desktop = plan?['dns'];
    final content = const JsonEncoder.withIndent('  ').convert({
      'desktop-saved': desktop,
      'effective-generated': generated,
      'desktop-proxy-bypass': plan?['proxyBypass'],
      'native-proxy-bypass': ref.read(networkSettingProvider).bypassDomain,
    });
    if (!mounted) return;
    try {
      await partySecureWindow(true);
      if (!mounted) return;
      await pushNestedPage<void>(
        context,
        EditorPage(title: l.partyDnsView, content: content),
      );
    } finally {
      await partySecureWindow(false);
    }
  });

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    return Scaffold(
      title: l.partyRestore,
      isLoading: _busy,
      body: SectionsView(
        children: [
          generateSection(
            title: l.remote,
            items: [
              ListItem(
                title: Text(l.partyWebdav),
                onTap: _busy ? null : _webdav,
              ),
            ],
          ),
          generateSection(
            title: l.local,
            items: [
              ListItem(title: Text(l.partyLocal), onTap: _busy ? null : _local),
              ListItem(
                title: Text(l.partyDnsView),
                subtitle: Text(l.partyDnsHint),
                onTap: _busy ? null : _viewDns,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PartyDavForm extends StatefulWidget {
  const _PartyDavForm({this.initial});
  final PartyDavAccount? initial;

  @override
  State<_PartyDavForm> createState() => _PartyDavFormState();
}

class _PartyDavFormState extends State<_PartyDavForm> {
  late final _address = TextEditingController(text: widget.initial?.address);
  late final _directory = TextEditingController(
    text: widget.initial?.directory ?? 'clash-party',
  );
  late final _user = TextEditingController(text: widget.initial?.user);
  late final _password = TextEditingController(text: widget.initial?.password);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    _directory.dispose();
    _user.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final l = context.appLocalizations;
    final account = PartyDavAccount(
      _address.text,
      _directory.text,
      _user.text,
      _password.text,
    );
    try {
      account.collection();
    } catch (_) {
      setState(() => _error = l.addressTip);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    var saved = false;
    try {
      saved = await savePartyDav(account);
    } catch (_) {}
    if (!mounted) return;
    if (!saved &&
        await dialogs.showMessage(
              title: l.partyRestore,
              message: TextSpan(text: l.partySecureUnavailable),
              confirmText: l.partyContinue,
            ) !=
            true) {
      if (mounted) setState(() => _saving = false);
      return;
    }
    if (mounted) Navigator.pop(context, account);
  }

  Future<void> _clear() async {
    try {
      await clearPartyDav();
      if (!mounted) return;
      setState(() {
        _address.clear();
        _directory.text = 'clash-party';
        _user.clear();
        _password.clear();
        _error = null;
      });
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = context.appLocalizations.partySecureUnavailable,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    return FormPage(
      title: l.partyWebdav,
      onSave: _submit,
      error: _error,
      saving: _saving,
      children: [
        generateSection(
          items: [
            FormRow(
              title: l.address,
              trailing: FormRowTextField(
                controller: _address,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableIMEPersonalizedLearning: false,
              ),
            ),
            FormRow(
              title: l.partyDirectory,
              trailing: FormRowTextField(controller: _directory),
            ),
            FormRow(
              title: l.account,
              trailing: FormRowTextField(
                controller: _user,
                autocorrect: false,
                enableIMEPersonalizedLearning: false,
              ),
            ),
            FormRow(
              title: l.password,
              trailing: FormRowSecretTextField(controller: _password),
            ),
          ],
        ),
        generateSection(
          items: [
            FormRow(title: l.partyReadonlyOptions),
            FormRow(title: l.delete, onPressed: _saving ? null : _clear),
          ],
        ),
      ],
    );
  }
}
