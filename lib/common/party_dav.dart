import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xml/xml.dart';

import 'party_backup.dart';

final class PartyDavAccount {
  const PartyDavAccount(this.address, this.directory, this.user, this.password);
  final String address;
  final String directory;
  final String user;
  final String password;

  Uri collection() {
    final uri = Uri.tryParse(address.trim());
    if (uri == null ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        _unsafePath(address) ||
        _unsafePath(directory) ||
        user.contains(':') ||
        [address, directory, user, password].any(
          (s) => s.length > 4096 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(s),
        )) {
      throw const PartyBackupException('PARTY_DAV_ADDRESS');
    }
    final dir = directory
        .trim()
        .replaceFirst(RegExp(r'^/'), '')
        .replaceFirst(RegExp(r'/$'), '');
    final parts = [
      ...uri.pathSegments.where((s) => s.isNotEmpty),
      if (dir.isNotEmpty) ...dir.split('/'),
    ];
    if (parts.any((p) => !_safeSegment(p))) {
      throw const PartyBackupException('PARTY_DAV_DIRECTORY');
    }
    return uri.replace(pathSegments: [...parts, '']);
  }

  bool get needsHttpConsent => collection().scheme == 'http';
}

bool _unsafePath(String raw) => RegExp(
  r'(?:^|/)(?:\.|%2e){1,2}(?:/|$)|%2f|%5c',
  caseSensitive: false,
).hasMatch(raw);

bool _safeSegment(String value) =>
    value.isNotEmpty &&
    value != '.' &&
    value != '..' &&
    !RegExp(r'[/\\%\x00-\x1f\x7f]').hasMatch(value);

final class _DirectHttp extends HttpOverrides {}

final class PartyDav {
  PartyDav(this.account, {required bool allowHttp})
    : root = account.collection() {
    if (root.scheme == 'http' && !allowHttp) {
      throw const PartyBackupException('PARTY_HTTP_CONFIRM');
    }
  }

  final PartyDavAccount account;
  final Uri root;
  final _listed = <String>{};

  HttpClient _client() => _DirectHttp().createHttpClient(null)
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = const Duration(seconds: 15)
    ..autoUncompress = false
    ..findProxy = (_) => 'DIRECT';

  Future<HttpClientResponse> _request(
    HttpClient client,
    String method,
    Uri uri,
  ) async {
    final request = await client
        .openUrl(method, uri)
        .timeout(const Duration(seconds: 15));
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    if (account.user.isNotEmpty || account.password.isNotEmpty) {
      final value = base64Encode(
        utf8.encode('${account.user}:${account.password}'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Basic $value');
    }
    if (method == 'PROPFIND') {
      request.headers.set('Depth', '1');
      request.headers.contentType = ContentType(
        'application',
        'xml',
        charset: 'utf-8',
      );
      final body = utf8.encode(
        '<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/></d:prop></d:propfind>',
      );
      request.contentLength = body.length;
      request.add(body);
    }
    return request.close().timeout(const Duration(seconds: 15));
  }

  Future<List<String>> list() async {
    final client = _client();
    _listed.clear();
    try {
      final response = await _request(client, 'PROPFIND', root);
      if (response.statusCode != 207) {
        throw PartyBackupException('PARTY_DAV_HTTP_${response.statusCode}');
      }
      const maxXml = 2 * 1024 * 1024;
      final watch = Stopwatch()..start();
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 15))) {
        if (watch.elapsed > const Duration(seconds: 60) ||
            bytes.length + chunk.length > maxXml) {
          throw const PartyBackupException('PARTY_DAV_SIZE');
        }
        bytes.addAll(chunk);
      }
      if (response.headers.value(HttpHeaders.contentEncodingHeader)
          case final String encoding
          when encoding.toLowerCase() != 'identity') {
        throw const PartyBackupException('PARTY_DAV_PROTOCOL');
      }
      _listed.addAll(parsePartyListing(root, utf8.decode(bytes)));
      return _listed.toList()..sort((a, b) => b.compareTo(a));
    } on PartyBackupException {
      rethrow;
    } on TimeoutException {
      throw const PartyBackupException('PARTY_DAV_TIMEOUT');
    } on TlsException {
      throw const PartyBackupException('PARTY_DAV_TLS');
    } on SocketException {
      throw const PartyBackupException('PARTY_DAV_NETWORK');
    } on HttpException {
      throw const PartyBackupException('PARTY_DAV_PROTOCOL');
    } on FormatException {
      throw const PartyBackupException('PARTY_DAV_XML');
    } catch (_) {
      throw const PartyBackupException('PARTY_DAV_LIST');
    } finally {
      client.close(force: true);
    }
  }

  Future<void> download(String name, File target) async {
    if (!_listed.contains(name) || !_safeSegment(name)) {
      throw const PartyBackupException('PARTY_DAV_SELECTION');
    }
    final client = _client();
    try {
      final uri = root.replace(
        pathSegments: [...root.pathSegments.where((s) => s.isNotEmpty), name],
      );
      final response = await _request(client, 'GET', uri);
      if (response.statusCode != 200) {
        throw PartyBackupException('PARTY_DAV_HTTP_${response.statusCode}');
      }
      if (response.contentLength > partyMaxZip) {
        throw const PartyBackupException('PARTY_DAV_SIZE');
      }
      final file = await target.open(mode: FileMode.write);
      var count = 0;
      final watch = Stopwatch()..start();
      try {
        await for (final chunk in response.timeout(
          const Duration(seconds: 15),
        )) {
          count += chunk.length;
          if (watch.elapsed > const Duration(seconds: 120) ||
              count > partyMaxZip) {
            throw const PartyBackupException('PARTY_DAV_SIZE');
          }
          await file.writeFrom(chunk);
        }
        if (response.contentLength >= 0 && count != response.contentLength) {
          throw const PartyBackupException('PARTY_DAV_DOWNLOAD');
        }
      } finally {
        await file.close();
      }
    } on PartyBackupException {
      if (await target.exists()) await target.delete();
      rethrow;
    } catch (_) {
      if (await target.exists()) await target.delete();
      throw const PartyBackupException('PARTY_DAV_DOWNLOAD');
    } finally {
      client.close(force: true);
    }
  }
}

List<String> parsePartyListing(Uri root, String source) {
  if (source.length > 2 * 1024 * 1024 ||
      RegExp(r'<!\s*(DOCTYPE|ENTITY)', caseSensitive: false).hasMatch(source)) {
    throw const PartyBackupException('PARTY_DAV_XML');
  }
  try {
    final document = XmlDocument.parse(source);
    bool dav(XmlElement element, String name) =>
        element.name.local == name && element.name.namespaceUri == 'DAV:';
    if (!dav(document.rootElement, 'multistatus')) {
      throw const PartyBackupException('PARTY_DAV_XML');
    }
    final prefix = root.pathSegments.where((s) => s.isNotEmpty).toList();
    final names = <String>{};
    for (final response in document.descendants.whereType<XmlElement>().where(
      (e) => dav(e, 'response'),
    )) {
      final href = response.childElements
          .where((e) => dav(e, 'href'))
          .firstOrNull;
      if (href == null) continue;
      final valid = response.childElements
          .where((e) => dav(e, 'propstat'))
          .where(
            (e) => e.childElements.any(
              (s) =>
                  dav(s, 'status') && RegExp(r'\s200\s').hasMatch(s.innerText),
            ),
          );
      if (valid.isEmpty ||
          valid.any(
            (p) => p.descendants.whereType<XmlElement>().any(
              (e) => dav(e, 'collection'),
            ),
          )) {
        continue;
      }
      if (_unsafePath(href.innerText.trim())) continue;
      final raw = Uri.tryParse(href.innerText.trim());
      if (raw == null ||
          raw.hasQuery ||
          raw.hasFragment ||
          raw.userInfo.isNotEmpty ||
          raw.pathSegments
              .where((s) => s.isNotEmpty)
              .any((s) => !_safeSegment(s))) {
        continue;
      }
      final resolved = root.resolveUri(raw);
      if (resolved.scheme != root.scheme ||
          resolved.host != root.host ||
          resolved.port != root.port ||
          resolved.path.endsWith('/')) {
        continue;
      }
      final parts = resolved.pathSegments;
      if (parts.length != prefix.length + 1 ||
          List.generate(
            prefix.length,
            (i) => parts[i] == prefix[i],
          ).contains(false)) {
        continue;
      }
      final name = parts.last;
      if (_safeSegment(name) && name.toLowerCase().endsWith('.zip')) {
        names.add(name);
      }
      if (names.length > 2048) {
        throw const PartyBackupException('PARTY_DAV_ENTRIES');
      }
    }
    return names.toList();
  } on PartyBackupException {
    rethrow;
  } catch (_) {
    throw const PartyBackupException('PARTY_DAV_XML');
  }
}
