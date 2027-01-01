import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/constant.dart';
import 'package:flutter/services.dart';

import 'party_dav.dart';

const _channel = MethodChannel('$packageName/app');

Future<PartyDavAccount?> readPartyDav() async {
  if (!Platform.isAndroid) return null;
  final text = await _channel.invokeMethod<String>('partyDavLoad');
  if (text == null) return null;
  final data = jsonDecode(text) as Map<String, Object?>;
  final account = PartyDavAccount(
    data['address'] as String,
    data['directory'] as String,
    data['user'] as String,
    data['password'] as String,
  );
  account.collection();
  return account;
}

Future<bool> savePartyDav(PartyDavAccount account) async {
  if (!Platform.isAndroid) return false;
  account.collection();
  return await _channel.invokeMethod<bool>(
        'partyDavSave',
        jsonEncode({
          'address': account.address,
          'directory': account.directory,
          'user': account.user,
          'password': account.password,
        }),
      ) ==
      true;
}

Future<void> clearPartyDav() async {
  if (Platform.isAndroid) await _channel.invokeMethod<bool>('partyDavClear');
}

Future<void> partySecureWindow(bool secure) async {
  if (Platform.isAndroid) {
    await _channel.invokeMethod<bool>('partySecureWindow', secure);
  }
}
