import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart';
import 'package:yaml/yaml.dart';

const partyMaxZip = 32 * 1024 * 1024;
const partyMaxExpanded = 64 * 1024 * 1024;
const partyMaxConfig = 4 * 1024 * 1024;
const partyMaxScript = 256 * 1024;
const partyMaxEntries = 2048;
const partyScriptMarker = '// clash-party imported override v1';

final class PartyBackupException implements Exception {
  const PartyBackupException(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

void _require(bool condition, String reason) {
  if (!condition) throw PartyBackupException(reason);
}

typedef PartyMap = Map<String, Object?>;

PartyMap _map(Object? value) {
  _require(value is Map<String, Object?>, 'PARTY_MAPPING');
  return value as PartyMap;
}

List<Object?> _list(Object? value) {
  _require(value is List<Object?>, 'PARTY_SEQUENCE');
  return value as List<Object?>;
}

String _string(Object? value) {
  _require(value is String, 'PARTY_STRING');
  return value as String;
}

String _id(Object? value) {
  final id = _string(value);
  _require(
    RegExp(r'^[A-Za-z0-9_.-]{1,128}$').hasMatch(id) && id != '.' && id != '..',
    'PARTY_ID',
  );
  return id;
}

bool _safeKey(String key) =>
    !const {'__proto__', 'constructor', 'prototype'}.contains(key);

PartyMap partyYaml(String text, {Set<String>? only}) {
  _require(utf8.encode(text).length <= partyMaxConfig, 'PARTY_SIZE');
  var nodes = 0;
  var chars = 0;
  Object? convert(YamlNode node, int depth, {String? key}) {
    _require(depth <= 48 && ++nodes <= 150000, 'PARTY_YAML_LIMIT');
    if (node is YamlMap) {
      final result = <String, Object?>{};
      for (final entry in node.nodes.entries) {
        if (entry.key is YamlScalar && entry.key.value == '<<') {
          final merge = convert(entry.value, depth + 1);
          final maps = merge is List ? merge : [merge];
          for (final item in maps) {
            for (final pair in _map(item).entries) {
              result.putIfAbsent(pair.key, () => pair.value);
            }
          }
        }
      }
      for (final entry in node.nodes.entries) {
        if (depth == 0 && only != null && !only.contains(entry.key.value)) {
          continue;
        }
        final name = _string(entry.key.value);
        if (name == '<<') continue;
        chars += name.length;
        _require(chars <= partyMaxConfig && _safeKey(name), 'PARTY_YAML_KEY');
        result[name] = convert(entry.value, depth + 1, key: name);
      }
      if (depth == 0 && only != null) {
        result.removeWhere((key, _) => !only.contains(key));
      }
      return result;
    }
    if (node is YamlList) {
      return [for (final value in node.nodes) convert(value, depth + 1)];
    }
    final value = node.value;
    if (key == 'short-id' &&
        node is YamlScalar &&
        node.style == ScalarStyle.PLAIN &&
        value != null &&
        value is! String) {
      return node.span.text;
    }
    if (value is String) {
      chars += value.length;
      _require(chars <= partyMaxConfig, 'PARTY_YAML_LIMIT');
    } else {
      _require(
        value == null || value is bool || value is num && value.isFinite,
        'PARTY_YAML_VALUE',
      );
    }
    return value;
  }

  try {
    return _map(convert(loadYamlNode(text), 0));
  } on PartyBackupException {
    rethrow;
  } catch (_) {
    throw const PartyBackupException('PARTY_YAML');
  }
}

bool _url(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
      const {'http', 'https'}.contains(uri.scheme) &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasFragment;
}

bool _needed(String name) =>
    const {
      'profile.yaml',
      'override.yaml',
      'config.yaml',
      'mihomo.yaml',
    }.contains(name) ||
    RegExp(r'^(?:profiles|rules)/[^/]+\.yaml$').hasMatch(name) ||
    RegExp(r'^override/[^/]+\.(?:yaml|js)$').hasMatch(name);

String _path(String name) {
  _require(
    name.isNotEmpty &&
        name.length <= 512 &&
        !name.startsWith('/') &&
        !name.contains('\\') &&
        !name.contains(':') &&
        !RegExp(r'[\x00-\x1f\x7f]').hasMatch(name),
    'PARTY_ZIP_PATH',
  );
  final canonical = name.endsWith('/')
      ? name.substring(0, name.length - 1)
      : name;
  _require(
    canonical.split('/').every((p) => p.isNotEmpty && p != '.' && p != '..'),
    'PARTY_ZIP_PATH',
  );
  return canonical;
}

Map<String, String> _readArchive(String path) {
  final file = File(path);
  _require(file.lengthSync() <= partyMaxZip, 'PARTY_ZIP_SIZE');
  final input = InputFileStream(path);
  try {
    final directory = ZipDirectory();
    final entries = <String, String>{};
    final seen = <String>{};
    var count = 0;
    var expanded = 0;
    for (final header in directory.headers(input, verify: true)) {
      _require(++count <= partyMaxEntries, 'PARTY_ZIP_ENTRIES');
      final name = _path(header.filename);
      _require(seen.add(name.toLowerCase()), 'PARTY_ZIP_DUPLICATE');
      final mode = (header.externalFileAttributes >> 16) & 0xf000;
      _require(
        mode != 0xa000 &&
            header.generalPurposeBitFlag & 1 == 0 &&
            const {0, 8}.contains(header.compressionMethod),
        'PARTY_ZIP_UNSUPPORTED',
      );
      final size = header.uncompressedSize;
      expanded += size;
      _require(size >= 0 && expanded <= partyMaxExpanded, 'PARTY_ZIP_EXPANDED');
      if (header.filename.endsWith('/')) {
        _require(size == 0, 'PARTY_ZIP_DIRECTORY');
        continue;
      }
      final needed = _needed(name);
      if (needed) {
        _require(
          size <= (name.endsWith('.js') ? partyMaxScript : partyMaxConfig),
          'PARTY_ENTRY_SIZE',
        );
      }
      final entry = header.file;
      _require(
        entry != null &&
            entry.filename == header.filename &&
            entry.uncompressedSize == size &&
            entry.hasCrc32,
        'PARTY_ZIP_INVALID',
      );
      entry!.verify = true;
      entry.throwOnError = true;
      if (needed) {
        final output = OutputMemoryStream(size: size);
        entry.decompress(output);
        final bytes = output.getBytes();
        _require(
          bytes.length == size && getCrc32(bytes) == header.crc32,
          'PARTY_ZIP_CRC',
        );
        entries[name] = utf8.decode(bytes);
      } else {
        _require(entry.verifyCrc32(), 'PARTY_ZIP_CRC');
      }
    }
    _require(
      directory.filePosition >= 0 &&
          count == directory.totalCentralDirectoryEntries &&
          directory.numberOfThisDisk == 0 &&
          directory.diskWithTheStartOfTheCentralDirectory == 0,
      'PARTY_ZIP_INVALID',
    );
    _require(
      entries.containsKey('profile.yaml') && !seen.contains('config.json'),
      'PARTY_BACKUP_FORMAT',
    );
    return entries;
  } on PartyBackupException {
    rethrow;
  } catch (_) {
    throw const PartyBackupException('PARTY_ZIP_INVALID');
  } finally {
    input.closeSync();
  }
}

Map<String, PartyMap> _items(PartyMap data) {
  final result = <String, PartyMap>{};
  for (final value in _list(data['items'])) {
    final item = _map(value);
    final id = _id(item['id']);
    _require(!result.containsKey(id), 'PARTY_DUPLICATE_ID');
    result[id] = item;
  }
  return result;
}

bool _flag(PartyMap data, String key) {
  final value = data[key];
  _require(value == null || value is bool, 'PARTY_DNS_SWITCH');
  return value == true;
}

/// Desktop system-proxy bypasses have no TUN-routing meaning. Preserve the
/// exact list, and distinguish Windows-only patterns and CIDRs from Android
/// HTTP proxy exclusions so an import never silently drops an entry.
final class PartyProxyBypass {
  const PartyProxyBypass(this.saved, this.compatible, this.unsupported);
  final List<String> saved;
  final List<String> compatible;
  final List<String> unsupported;

  static PartyProxyBypass? fromApp(PartyMap app) {
    final proxy = app['sysProxy'];
    if (proxy == null) return null;
    final settings = _map(proxy);
    if (!settings.containsKey('bypass')) return null;
    final entries = _list(settings['bypass']);
    _require(entries.length <= 2048, 'PARTY_BYPASS_LIMIT');
    final saved = <String>[];
    final compatible = <String>[];
    final unsupported = <String>[];
    final seen = <String>{};
    for (final raw in entries) {
      final entry = _string(raw).trim();
      _require(
        entry.isNotEmpty &&
            entry.length <= 253 &&
            !RegExp(r'[\x00-\x20\x7f]').hasMatch(entry),
        'PARTY_BYPASS_ENTRY',
      );
      saved.add(entry);
      if (!seen.add(entry.toLowerCase())) continue;
      // Android's proxy exclusion list accepts domain/IP wildcard patterns
      // used by FlClash's own defaults, not Windows <local>, ? or CIDR.
      final valid =
          !entry.contains('/') &&
          !entry.contains('?') &&
          entry.toLowerCase() != '<local>' &&
          (RegExp(
                r'^[a-zA-Z0-9*_-]+(?:\.[a-zA-Z0-9*_-]+)*\.?$',
              ).hasMatch(entry) ||
              InternetAddress.tryParse(entry) != null);
      (valid ? compatible : unsupported).add(entry);
    }
    return PartyProxyBypass(saved, compatible, unsupported);
  }

  PartyMap toJson() => {
    'saved': saved,
    'compatible': compatible,
    'unsupported': unsupported,
  };
}

PartyMap _checkedPolicy(Object? value) {
  final map = _map(value);
  for (final entry in map.entries) {
    final v = entry.value;
    _require(
      entry.key.isNotEmpty &&
          (v is String && v.trim().isNotEmpty ||
              v is List &&
                  v.isNotEmpty &&
                  v.every((s) => s is String && s.trim().isNotEmpty)),
      'PARTY_DNS_POLICY',
    );
  }
  return map;
}

const _routingFields = [
  'proxies',
  'proxy-groups',
  'proxy-providers',
  'rule-providers',
  'rules',
  'sub-rules',
];

final class PartySelection {
  const PartySelection({
    required this.id,
    required this.label,
    required this.url,
    required this.original,
    required this.plan,
    required this.hasJs,
  });
  final String id;
  final String label;
  final String url;
  final String original;
  final PartyMap plan;
  final bool hasJs;

  String script(
    String template, {
    Set<String> approvedIgnoredFields = const {},
    bool forceDesktopDns = false,
  }) {
    _require(
      approvedIgnoredFields.every(
        const {'global-client-fingerprint', 'clash-for-android'}.contains,
      ),
      'PARTY_COMPATIBILITY_APPROVAL',
    );
    final output = template.replaceFirst(
      '/*__PARTY_PLAN__*/null',
      jsonEncode({
        ...plan,
        if (forceDesktopDns && plan['dns'] is PartyMap)
          'dns': {..._map(plan['dns']), 'force': true},
        if (approvedIgnoredFields.isNotEmpty)
          'compatibility': approvedIgnoredFields.toList()..sort(),
      }),
    );
    _require(
      output != template && utf8.encode(output).length <= partyMaxConfig,
      'PARTY_SCRIPT_SIZE',
    );
    return '$partyScriptMarker\n$output';
  }
}

final class PartyBackup {
  PartyBackup._(
    this._entries,
    this._profiles,
    this._overrides,
    this.currentId,
    this._desktop,
    this._app,
  );

  factory PartyBackup.read(String path) {
    final entries = _readArchive(path);
    final config = partyYaml(entries.remove('profile.yaml')!);
    final profiles = _items(config);
    _require(profiles.isNotEmpty, 'PARTY_NO_PROFILES');
    final overrideText = entries.remove('override.yaml');
    final overrides = overrideText == null
        ? <String, PartyMap>{}
        : _items(partyYaml(overrideText));
    _require(
      overrideText != null ||
          !entries.keys.any((key) => key.startsWith('override/')),
      'PARTY_OVERRIDE_INDEX',
    );
    final current = config['current'];
    final controlled = entries.remove('mihomo.yaml');
    final desktop = controlled == null
        ? null
        : partyYaml(controlled, only: {'dns', 'hosts', ..._routingFields});
    final appText = entries.remove('config.yaml');
    final app = appText == null
        ? <String, Object?>{}
        : partyYaml(
            appText,
            only: {
              'controlDns',
              'disableDnsOverrideGuard',
              'useNameserverPolicy',
              'nameserverPolicy',
              'sysProxy',
            },
          );
    return PartyBackup._(
      entries,
      profiles,
      overrides,
      current is String && profiles.containsKey(current) ? current : null,
      desktop,
      app,
    );
  }

  final Map<String, String> _entries;
  final Map<String, PartyMap> _profiles;
  final Map<String, PartyMap> _overrides;
  final String? currentId;
  final PartyMap? _desktop;
  final PartyMap _app;

  Map<String, String> get names => {
    for (final entry in _profiles.entries)
      entry.key: _profileName(entry.value['name']),
  };

  String _profileName(Object? value) {
    final name = _string(value);
    _require(
      name.trim().isNotEmpty && name.length <= 256,
      'PARTY_PROFILE_NAME',
    );
    return name;
  }

  PartySelection select(String id) {
    final profile = _profiles[_id(id)];
    _require(profile != null, 'PARTY_PROFILE_MISSING');
    final p = profile!;
    final name = _profileName(p['name']);
    _require(
      name.trim().isNotEmpty && name.length <= 256,
      'PARTY_PROFILE_NAME',
    );
    _require(
      p.keys.every(
        const {
          'id',
          'type',
          'name',
          'url',
          'file',
          'interval',
          'home',
          'customHome',
          'updated',
          'override',
          'useProxy',
          'extra',
          'substore',
          'allowFixedInterval',
          'autoUpdate',
          'authToken',
          'userAgent',
          'ageSecretKey',
          'updateTimeout',
          'pluginId',
          'nodeSource',
        }.contains,
      ),
      'PARTY_PROFILE_METADATA',
    );
    final type = p['type'];
    _require(type == 'remote' || type == 'local', 'PARTY_PROFILE_TYPE');
    for (final key in [
      'ageSecretKey',
      'authToken',
      'userAgent',
      'nodeSource',
      'substore',
      'pluginId',
      'useProxy',
      'updateTimeout',
    ]) {
      final value = p[key];
      _require(
        value == null || value == false || value == '' || value == 0,
        'PARTY_PROFILE_FEATURE',
      );
    }
    final url = type == 'remote' ? _string(p['url']) : '';
    _require(type != 'remote' || _url(url), 'PARTY_SUBSCRIPTION_URL');
    final original = _entries['profiles/$id.yaml'];
    _require(original != null, 'PARTY_PROFILE_MISSING');
    partyYaml(original!);
    final globals = [
      for (final entry in _overrides.entries)
        if (_flag(entry.value, 'global')) entry.key,
    ];
    final ordered = <String>{
      ...globals,
      for (final entry in _list(p['override'] ?? <Object?>[])) _id(entry),
    };
    _require(ordered.length <= 100, 'PARTY_OVERRIDE_COUNT');
    final patches = <PartyMap>[];
    var hasJs = false;
    for (final oid in ordered) {
      final item = _overrides[oid];
      _require(item != null, 'PARTY_OVERRIDE_MISSING');
      final ext = item!['ext'];
      _require(ext == 'yaml' || ext == 'js', 'PARTY_OVERRIDE_TYPE');
      final content = _entries['override/$oid.$ext'];
      _require(content != null, 'PARTY_OVERRIDE_MISSING');
      hasJs |= ext == 'js';
      patches.add({
        'id': oid,
        'ext': ext,
        'content': ext == 'yaml' ? partyYaml(content!) : content!,
      });
    }
    final rules = _entries['rules/$id.yaml'];
    final rulePlan = rules == null ? <String, Object?>{} : partyYaml(rules);
    for (final entry in rulePlan.entries) {
      _require(
        const {'prepend', 'append', 'delete'}.contains(entry.key),
        'PARTY_RULE_OPERATION',
      );
      for (final rule in _list(entry.value)) {
        _string(rule);
      }
    }
    final desktop = _desktop ?? <String, Object?>{};
    final app = _app;
    final bypass = PartyProxyBypass.fromApp(app);
    final hasDns =
        desktop.containsKey('dns') ||
        desktop.containsKey('hosts') ||
        app.keys.any(
          const {
            'controlDns',
            'disableDnsOverrideGuard',
            'useNameserverPolicy',
            'nameserverPolicy',
          }.contains,
        );
    final plan = <String, Object?>{
      'overrides': patches,
      'rules': rulePlan,
      'routing': {
        for (final field in _routingFields)
          if (desktop.containsKey(field)) field: desktop[field],
      },
      if (bypass != null) 'proxyBypass': bypass.toJson(),
      if (hasDns)
        'dns': {
          'control': _flag(app, 'controlDns'),
          'disableGuard': _flag(app, 'disableDnsOverrideGuard'),
          'usePolicy': _flag(app, 'useNameserverPolicy'),
          if (app.containsKey('nameserverPolicy'))
            'savedPolicy': _checkedPolicy(app['nameserverPolicy']),
          if (desktop.containsKey('dns')) 'dns': _map(desktop['dns']),
          if (desktop.containsKey('hosts')) 'hosts': _map(desktop['hosts']),
        },
    };
    _require(
      utf8.encode(jsonEncode(plan)).length <= partyMaxConfig,
      'PARTY_PLAN_SIZE',
    );
    return PartySelection(
      id: id,
      label: name,
      url: url,
      original: original,
      plan: plan,
      hasJs: hasJs,
    );
  }
}

PartyMap? partyPlanSnapshot(String script) {
  if (!script.startsWith('$partyScriptMarker\n') ||
      script.length > partyMaxConfig) {
    return null;
  }
  final match = RegExp(
    r'^  const plan = (.+);$',
    multiLine: true,
  ).firstMatch(script);
  if (match == null) return null;
  try {
    return _map(jsonDecode(match.group(1)!));
  } catch (_) {
    return null;
  }
}

PartyMap? partyDnsSnapshot(String script) {
  final dns = partyPlanSnapshot(script)?['dns'];
  return dns is PartyMap ? dns : null;
}
