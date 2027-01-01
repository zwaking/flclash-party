import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/party_backup.dart';
import 'package:fl_clash/common/party_dav_store.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/profile.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class PartyDnsPolicyEntry extends StatelessWidget {
  const PartyDnsPolicyEntry({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    return Padding(
      padding: context.listInsets.page(top: 4, bottom: 8),
      child: generateGroup([
        ListItem.open(
          title: Text(l.partyDnsPolicy),
          subtitle: Text(l.partyDnsPolicyHint),
          widget: const _PartyDnsPolicyView(),
        ),
      ]),
    );
  }
}

typedef _ImportedProfile = ({Profile profile, PartyMap? dns});

class _PartyDnsPolicyView extends ConsumerStatefulWidget {
  const _PartyDnsPolicyView();

  @override
  ConsumerState<_PartyDnsPolicyView> createState() =>
      _PartyDnsPolicyViewState();
}

class _PartyDnsPolicyViewState extends ConsumerState<_PartyDnsPolicyView> {
  late final Future<List<_ImportedProfile>> _items;
  bool _opening = false;

  @override
  void initState() {
    super.initState();
    _items = _readImportedProfiles();
  }

  Future<List<_ImportedProfile>> _readImportedProfiles() async {
    final profiles = ref.read(profilesProvider);
    final current = ref.read(currentProfileIdProvider);
    final items = <_ImportedProfile>[];
    for (final profile in [
      ...profiles.where((p) => p.id == current),
      ...profiles.where((p) => p.id != current),
    ]) {
      final id = profile.scriptId;
      if (id == null) continue;
      final file = File(await appPath.getScriptPath('$id'));
      if (!await file.exists() || await file.length() > partyMaxConfig) {
        continue;
      }
      final plan = partyPlanSnapshot(await file.readAsString());
      if (plan == null) continue;
      items.add((
        profile: profile,
        dns: plan['dns'] is PartyMap ? plan['dns'] as PartyMap : null,
      ));
    }
    return items;
  }

  Future<void> _open(_ImportedProfile item) async {
    if (_opening) return;
    setState(() => _opening = true);
    try {
      await partySecureWindow(true);
      if (!mounted) return;
      await pushNestedPage<void>(context, _PartyDnsPolicyDetails(item: item));
    } catch (_) {
      if (mounted) {
        await dialogs.showAlert(
          message: TextSpan(
            text: context.appLocalizations.partyDnsPreviewFailed,
          ),
        );
      }
    } finally {
      await partySecureWindow(false);
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final current = ref.watch(currentProfileIdProvider);
    return Scaffold(
      title: l.partyDnsPolicy,
      body: FutureBuilder<List<_ImportedProfile>>(
        future: _items,
        builder: (context, snapshot) {
          final items = snapshot.data;
          if (items == null || items.isEmpty) {
            return Center(
              child: Text(
                snapshot.hasError
                    ? l.partyDnsPreviewFailed
                    : items == null
                    ? l.loading
                    : l.partyNoProfiles,
              ),
            );
          }
          return CustomScrollView(
            slivers: [
              SliverSections(
                slivers: [
                  generateSliverSection(
                    title: l.partyChoose,
                    items: items,
                    itemBuilder: (item) => ListItem(
                      title: Text(item.profile.realLabel),
                      subtitle: item.profile.id == current
                          ? Text(l.partyDnsCurrentProfile)
                          : null,
                      onTap: _opening ? null : () => _open(item),
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

class _PartyDnsPolicyDetails extends ConsumerStatefulWidget {
  const _PartyDnsPolicyDetails({required this.item});

  final _ImportedProfile item;

  @override
  ConsumerState<_PartyDnsPolicyDetails> createState() =>
      _PartyDnsPolicyDetailsState();
}

class _PartyDnsPolicyDetailsState
    extends ConsumerState<_PartyDnsPolicyDetails> {
  late final Future<PartyMap> _generated;

  @override
  void initState() {
    super.initState();
    _generated = _readGenerated();
  }

  Future<PartyMap> _readGenerated() async {
    final text = await ref
        .read(setupActionProvider.notifier)
        .getPartyProfilePreview(widget.item.profile.id);
    if (text.trim().isEmpty) {
      throw const PartyBackupException('PARTY_DNS_PREVIEW');
    }
    final dns = partyYaml(text, only: {'dns'})['dns'];
    return dns is PartyMap ? dns : const {};
  }

  PartyMap _policy(Object? value) => value is PartyMap ? value : const {};

  String _serverText(Object? value) =>
      value is List ? value.join('\n') : value?.toString() ?? '';

  Widget _policySection(BuildContext context, String title, PartyMap policy) {
    final l = context.appLocalizations;
    return generateSliverSection(
      title: title,
      items: policy.isEmpty
          ? [MapEntry<String, Object?>(l.none, null)]
          : policy.entries.toList(),
      itemBuilder: (entry) => ListItem(
        title: Text(entry.key),
        subtitle: entry.value == null ? null : Text(_serverText(entry.value)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final saved = widget.item.dns;
    final controlled = _policy(saved?['dns']);
    final appPolicy = _policy(saved?['savedPolicy']);
    final savedPolicy = appPolicy.isNotEmpty
        ? appPolicy
        : _policy(controlled['nameserver-policy']);
    String status(Object? value) => value == true
        ? l.enabled
        : value == false
        ? l.disabled
        : l.unknown;
    return Scaffold(
      title: widget.item.profile.realLabel,
      body: FutureBuilder<PartyMap>(
        future: _generated,
        builder: (context, snapshot) {
          final generated = snapshot.data;
          return CustomScrollView(
            slivers: [
              SliverSections(
                slivers: [
                  SliverToBoxAdapter(
                    child: generateSection(
                      title: l.partyDnsSaved,
                      items: [
                        FormRow(
                          title: l.partyDnsOverride,
                          trailing: Text(status(saved?['control'])),
                        ),
                        FormRow(
                          title: l.partyDnsPolicy,
                          trailing: Text(status(saved?['usePolicy'])),
                        ),
                        FormRow(
                          title: l.partyDnsForced,
                          trailing: Text(
                            status(
                              saved == null ? null : saved['force'] == true,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  _policySection(context, l.partyDnsSavedPolicy, savedPolicy),
                  SliverToBoxAdapter(
                    child: generateSection(
                      title: l.partyDnsGenerated,
                      items: [
                        if (generated != null)
                          FormRow(
                            title: 'DNS',
                            trailing: Text(status(generated['enable'])),
                          )
                        else
                          ListItem(
                            title: Text(
                              snapshot.hasError
                                  ? l.partyDnsPreviewFailed
                                  : l.loading,
                            ),
                          ),
                      ],
                      footer: l.partyDnsPolicyReadOnly,
                    ),
                  ),
                  if (generated != null)
                    _policySection(
                      context,
                      l.partyDnsGeneratedPolicy,
                      _policy(generated['nameserver-policy']),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}
