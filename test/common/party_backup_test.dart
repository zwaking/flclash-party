import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:fl_clash/common/party_backup.dart';
import 'package:fl_clash/common/party_dav.dart';
import 'package:flutter_test/flutter_test.dart';

const _source =
    "proxies: [{name: P, type: ss, server: example.invalid, port: 443, cipher: aes-128-gcm, password: SYNTHETIC}]\nrules: ['MATCH,P']\n";

Map<String, String> fixture() => {
  'profile.yaml':
      "current: p\nitems: [{id: p, name: Synthetic, type: remote, url: 'https://example.invalid/sub?token=FAKE', override: [smart-core-override, local, global]}]\n",
  'profiles/p.yaml': _source,
  'override.yaml':
      'items: [{id: global, global: true, ext: yaml}, {id: local, ext: yaml}, {id: smart-core-override, ext: js}]',
  'override/global.yaml': "'+rules': ['DOMAIN,global.invalid,P']",
  'override/local.yaml': "'rules+': ['DOMAIN,local.invalid,P']",
  'override/smart-core-override.js':
      "function main(c){c.rules.push('DOMAIN,smart.invalid,P');return c}",
  'rules/p.yaml':
      "prepend: ['DOMAIN,one.invalid,P','1,DOMAIN,two.invalid,P','DOMAIN,three.invalid,DesktopPolicy']\ndelete: ['DOMAIN,global.invalid,P']",
  'config.yaml':
      'controlDns: true\nuseNameserverPolicy: true\nwebdavPassword: DO_NOT_IMPORT\n',
  'mihomo.yaml':
      'secret: DO_NOT_IMPORT\nproxy-groups: [{name: DesktopPolicy, type: select, proxies: [P]}]\ndns: {enable: true, nameserver: [192.0.2.53], proxy-server-nameserver: [192.0.2.54]}',
};

File writeFixture(Directory dir, Map<String, String> entries) {
  final archive = Archive();
  for (final entry in entries.entries) {
    archive.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  final file = File('${dir.path}/party.zip');
  final bytes = ZipEncoder().encode(archive);
  file.writeAsBytesSync(bytes);
  return file;
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('party-synthetic'));
  tearDown(() => dir.deleteSync(recursive: true));

  test(
    'desktop snapshots keep raw YAML and ordered deduplicated overrides',
    () {
      final backup = PartyBackup.read(writeFixture(dir, fixture()).path);
      expect(backup.currentId, 'p');
      expect(backup.names, {'p': 'Synthetic'});
      final selection = backup.select('p');
      expect(selection.original, _source);
      expect(selection.url, 'https://example.invalid/sub?token=FAKE');
      expect(selection.hasJs, isTrue);
      expect((selection.plan['overrides'] as List).map((o) => o['id']), [
        'global',
        'smart-core-override',
        'local',
      ]);
      expect(jsonEncode(selection.plan), isNot(contains('DO_NOT_IMPORT')));
      expect(jsonEncode(selection.plan), contains('DesktopPolicy'));
      final script = selection.script(
        File('assets/data/party_override.js').readAsStringSync(),
      );
      expect(script, startsWith(partyScriptMarker));
      expect(script, isNot(contains('/*__PARTY_PLAN__*/')));
    },
  );

  test('compatibility exception requires explicit supported approval', () {
    final selection = PartyBackup.read(
      writeFixture(dir, fixture()).path,
    ).select('p');
    final template = File('assets/data/party_override.js').readAsStringSync();
    expect(selection.script(template), isNot(contains('"compatibility":')));
    final approved = selection.script(
      template,
      approvedIgnoredFields: {'global-client-fingerprint', 'clash-for-android'},
    );
    expect(
      approved,
      contains(
        '"compatibility":["clash-for-android","global-client-fingerprint"]',
      ),
    );
    expect(selection.plan.containsKey('compatibility'), isFalse);
    expect(selection.original, _source);
    expect(
      () => selection.script(template, approvedIgnoredFields: {'lgbm-url'}),
      throwsA(isA<PartyBackupException>()),
    );
  });

  test(
    'app-only DNS policy and explicit bypass are restored without PAC or secrets',
    () {
      final entries = fixture()
        ..remove('mihomo.yaml')
        ..['config.yaml'] = '''controlDns: true
useNameserverPolicy: true
nameserverPolicy:
  +.synthetic.invalid: [192.0.2.53, 192.0.2.54]
sysProxy:
  enable: true
  bypass: [localhost, '127.*', '192.168.*', '<local>', '10.0.0.0/8', '*.synthetic.invalid']
  pacScript: DO_NOT_IMPORT
webdavPassword: DO_NOT_IMPORT
''';
      final selection = PartyBackup.read(
        writeFixture(dir, entries).path,
      ).select('p');
      final dns = selection.plan['dns'] as Map;
      expect(dns['savedPolicy'], {
        '+.synthetic.invalid': ['192.0.2.53', '192.0.2.54'],
      });
      final bypass = selection.plan['proxyBypass'] as Map;
      expect(bypass['saved'], [
        'localhost',
        '127.*',
        '192.168.*',
        '<local>',
        '10.0.0.0/8',
        '*.synthetic.invalid',
      ]);
      expect(bypass['compatible'], [
        'localhost',
        '127.*',
        '192.168.*',
        '*.synthetic.invalid',
      ]);
      expect(bypass['unsupported'], ['<local>', '10.0.0.0/8']);
      expect(jsonEncode(selection.plan), isNot(contains('DO_NOT_IMPORT')));
      final template = File('assets/data/party_override.js').readAsStringSync();
      expect(partyDnsSnapshot(selection.script(template))?['force'], isNull);
      final forced = selection.script(template, forceDesktopDns: true);
      expect(partyDnsSnapshot(forced)?['force'], isTrue);
      expect(partyPlanSnapshot(forced)?['proxyBypass'], bypass);
      expect(selection.original, _source);
    },
  );

  test('empty bypass is intentional, missing bypass preserves native list', () {
    expect(
      PartyBackup.read(
        writeFixture(dir, fixture()).path,
      ).select('p').plan['proxyBypass'],
      isNull,
    );
    final entries = fixture()..['config.yaml'] = 'sysProxy: {bypass: []}';
    final bypass =
        PartyBackup.read(
              writeFixture(dir, entries).path,
            ).select('p').plan['proxyBypass']
            as Map;
    expect(bypass['compatible'], isEmpty);
    expect(bypass['saved'], isEmpty);
  });

  test('invalid DNS policy and malformed bypass do not silently disappear', () {
    for (final app in [
      'nameserverPolicy: {example.invalid: 42}',
      'sysProxy: {bypass: [42]}',
      'sysProxy: {bypass: ["bad host"]}',
    ]) {
      final entries = fixture()..['config.yaml'] = app;
      expect(
        () => PartyBackup.read(writeFixture(dir, entries).path).select('p'),
        throwsA(isA<PartyBackupException>()),
      );
    }
  });

  test('rejects unsafe paths, duplicate case variants and missing files', () {
    for (final invalid in [
      '../escape',
      'profiles/../escape',
      '/outside',
      'PROFILE.YAML',
    ]) {
      expect(
        () => PartyBackup.read(
          writeFixture(dir, {...fixture(), invalid: 'x'}).path,
        ),
        throwsA(isA<PartyBackupException>()),
      );
    }
    final missing = fixture()..remove('override/local.yaml');
    expect(
      () => PartyBackup.read(writeFixture(dir, missing).path).select('p'),
      throwsA(isA<PartyBackupException>()),
    );
  });

  test('rejects archive filename with a raw Windows separator', () {
    final file = writeFixture(dir, {...fixture(), 'zzmark/x': 'fake'});
    final bytes = file.readAsBytesSync();
    final marker = utf8.encode('zzmark/x');
    var changes = 0;
    for (var i = 0; i <= bytes.length - marker.length; i++) {
      if (List.generate(
        marker.length,
        (j) => bytes[i + j] == marker[j],
      ).every((match) => match)) {
        bytes[i + 6] = 92;
        changes++;
      }
    }
    expect(changes, 2);
    file.writeAsBytesSync(bytes);
    expect(
      () => PartyBackup.read(file.path),
      throwsA(isA<PartyBackupException>()),
    );
  });

  test('rejects encrypted or unsupported metadata instead of skipping', () {
    final bad = fixture();
    bad['profile.yaml'] = bad['profile.yaml']!.replaceFirst(
      'name: Synthetic',
      'name: Synthetic, authToken: FAKE',
    );
    expect(
      () => PartyBackup.read(writeFixture(dir, bad).path).select('p'),
      throwsA(isA<PartyBackupException>()),
    );
  });

  test('YAML 1.2 and merge keys', () {
    final doc = partyYaml(
      'base: &b {x: 1, y: 2}\nchild: {<<: *b, y: 3}\nshort-id: 0012\nname: on',
    );
    expect(doc['child'], {'x': 1, 'y': 3});
    expect(doc['short-id'], '0012');
    expect(doc['name'], 'on');
  });

  test('DAV requires explicit HTTP consent and only direct ZIP children', () {
    const account = PartyDavAccount(
      'http://192.0.2.1/dav',
      'clash-party',
      'test',
      'secret',
    );
    expect(account.needsHttpConsent, isTrue);
    expect(
      () => PartyDav(account, allowHttp: false),
      throwsA(isA<PartyBackupException>()),
    );
    final root = account.collection();
    expect(root.toString(), 'http://192.0.2.1/dav/clash-party/');
    String response(String href, {bool collection = false}) =>
        '<d:response><d:href>$href</d:href><d:propstat><d:prop><d:resourcetype>${collection ? '<d:collection/>' : ''}</d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';
    final xml =
        '<d:multistatus xmlns:d="DAV:">${response('/dav/clash-party/ok.zip')}${response('/dav/clash-party/folder.zip', collection: true)}${response('http://evil.invalid/dav/clash-party/evil.zip')}${response('/dav/clash-party/sub/nested.zip')}${response('/dav/clash-party/encoded%2Fbad.zip')}</d:multistatus>';
    expect(parsePartyListing(root, xml), ['ok.zip']);
    expect(
      () => parsePartyListing(root, '<!DOCTYPE x><x/>'),
      throwsA(isA<PartyBackupException>()),
    );
  });
  test(
    'read-only WebDAV uses only PROPFIND and selected GET, never redirects',
    () async {
      final methods = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        methods.add(request.method);
        expect(
          request.headers.value('authorization'),
          'Basic ${base64Encode(utf8.encode("test:secret"))}',
        );
        if (request.method == 'PROPFIND') {
          expect(request.headers.value('depth'), '1');
          expect(request.headers.value('accept-encoding'), 'identity');
          expect(request.contentLength, greaterThan(0));
          final body = await utf8.decoder.bind(request).join();
          expect(body, contains('<d:getcontentlength/>'));
          request.response.statusCode = 207;
          request.response.write(
            '<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/clash-party/ok.zip</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/clash-party/redirect.zip</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>',
          );
        } else if (request.uri.path.endsWith('redirect.zip')) {
          request.response.statusCode = 302;
          request.response.headers.set('location', '/unexpected.zip');
        } else {
          expect(request.method, 'GET');
          expect(request.uri.path, '/dav/clash-party/ok.zip');
          request.response.add([1, 2, 3]);
        }
        await request.response.close();
      });
      try {
        final account = PartyDavAccount(
          'http://127.0.0.1:${server.port}/dav',
          'clash-party',
          'test',
          'secret',
        );
        final dav = PartyDav(account, allowHttp: true);
        expect(await dav.list(), ['redirect.zip', 'ok.zip']);
        final target = File('${dir.path}/download.zip');
        await expectLater(
          dav.download('unknown.zip', target),
          throwsA(isA<PartyBackupException>()),
        );
        await dav.download('ok.zip', target);
        expect(await target.readAsBytes(), [1, 2, 3]);
        await expectLater(
          dav.download('redirect.zip', target),
          throwsA(isA<PartyBackupException>()),
        );
        expect(methods, ['PROPFIND', 'GET', 'GET']);
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    },
  );

  test(
    'WebDAV reports safe HTTP status without exposing the response',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var status = 401;
      final requests = <String>[];
      final subscription = server.listen((request) async {
        requests.add(request.method);
        await request.drain<void>();
        request.response.statusCode = status;
        request.response.headers.set('location', '/secret-redirect');
        request.response.write('secret-response');
        await request.response.close();
      });
      try {
        final dav = PartyDav(
          PartyDavAccount(
            'http://127.0.0.1:${server.port}/dav',
            'clash-party',
            'test',
            'secret',
          ),
          allowHttp: true,
        );
        for (final code in [401, 403, 404, 405, 411, 302, 500]) {
          status = code;
          await expectLater(
            dav.list(),
            throwsA(
              isA<PartyBackupException>().having(
                (e) => e.reason,
                'reason',
                'PARTY_DAV_HTTP_$code',
              ),
            ),
          );
        }
        expect(requests, List.filled(7, 'PROPFIND'));
        status = 207;
        await expectLater(
          dav.list(),
          throwsA(
            isA<PartyBackupException>().having(
              (e) => e.reason,
              'reason',
              'PARTY_DAV_XML',
            ),
          ),
        );
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    },
  );

  test('rejects entries over the bounded YAML limit before decompression', () {
    final oversized = fixture();
    oversized['profiles/p.yaml'] = 'x' * (partyMaxConfig + 1);
    expect(
      () => PartyBackup.read(writeFixture(dir, oversized).path),
      throwsA(isA<PartyBackupException>()),
    );
  });
}
