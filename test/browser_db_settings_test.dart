import 'dart:convert';

import 'package:kdbx/kdbx.dart';
import 'package:test/test.dart';

void main() {
  group('BrowserDbSettings default match accuracy', () {
    for (final accuracy in MatchAccuracy.values) {
      test('${accuracy.name} survives toJson and fromJson', () {
        final json = BrowserDbSettings(defaultMatchAccuracy: accuracy).toJson();
        expect(BrowserDbSettings.fromJson(json).defaultMatchAccuracy, accuracy);
      });
    }

    test(
        'is stored as the plain name, as the browser add-on and Kee Vault 1 write it',
        () {
      expect(
          BrowserDbSettings(defaultMatchAccuracy: MatchAccuracy.Exact)
              .toMap()['defaultMatchAccuracy'],
          'Exact');
      expect(
          BrowserDbSettings.fromJson(
                  '{"version":3,"defaultMatchAccuracy":"Hostname"}')
              .defaultMatchAccuracy,
          MatchAccuracy.Hostname);
    });

    test('a missing or unknown value falls back to Domain', () {
      expect(BrowserDbSettings.fromJson('{"version":3}').defaultMatchAccuracy,
          MatchAccuracy.Domain);
      expect(
          BrowserDbSettings.fromJson('{"defaultMatchAccuracy":"Nonsense"}')
              .defaultMatchAccuracy,
          MatchAccuracy.Domain);
    });

    test(
        'a non-default value is kept when set on the file and the file is saved and re-read',
        () async {
      final format = KdbxFormat(null, null);
      final credentials = Credentials(ProtectedValue.fromString('pw'));
      final file =
          format.create(credentials, 'db', header: KdbxHeader.createV3());
      file.body.meta.browserSettings =
          BrowserDbSettings(defaultMatchAccuracy: MatchAccuracy.Exact);
      final reread = await format.read(await file.save(), credentials);
      expect(reread.body.meta.browserSettings.defaultMatchAccuracy,
          MatchAccuracy.Exact);
    });
  });

  group('unknown members are preserved', () {
    const stored =
        '{"version":3,"rootUUID":"abc","defaultMatchAccuracy":"Exact",'
        '"defaultPlaceholderHandling":"Enabled","displayPriorityField":true,'
        '"displayGlobalPlaceholderOption":true,'
        '"matchedURLAccuracyOverrides":{"a":"Exact"},'
        '"futureFlag":true,"nested":{"x":[1,2,{"y":null}]},"count":3}';

    Map<String, dynamic> decoded(String s) =>
        json.decode(s) as Map<String, dynamic>;

    test('read, copyWith, write, read', () {
      final settings = BrowserDbSettings.fromJson(stored);
      expect(settings.extraMembers.keys.toSet(),
          {'futureFlag', 'nested', 'count'});

      final changed =
          settings.copyWith(defaultMatchAccuracy: MatchAccuracy.Hostname);
      expect(changed.extraMembers, settings.extraMembers);

      final written = decoded(changed.toJson());
      expect(written['futureFlag'], true);
      expect(written['count'], 3);
      expect(written['nested'], {
        'x': [
          1,
          2,
          {'y': null}
        ]
      });
      expect(written['defaultMatchAccuracy'], 'Hostname');

      final reread = BrowserDbSettings.fromJson(changed.toJson());
      expect(reread, changed);
      expect(reread.extraMembers, settings.extraMembers);
    });

    test('an unchanged round trip writes the same members', () {
      expect(decoded(BrowserDbSettings.fromJson(stored).toJson()),
          decoded(stored));
    });

    test('modelled members take precedence over extra members', () {
      final settings = BrowserDbSettings(
          version: 4, extraMembers: {'version': 99, 'other': 1});
      final map = settings.toMap();
      expect(map['version'], 4);
      expect(map['other'], 1);
    });

    test('extra members are immutable and part of equality', () {
      final a = BrowserDbSettings.fromJson(stored);
      expect(() => a.extraMembers['x'] = 1, throwsUnsupportedError);
      final b = BrowserDbSettings.fromJson(
          stored.replaceFirst('"count":3', '"count":4'));
      expect(a, isNot(b));
      expect(a, BrowserDbSettings.fromJson(stored));
      expect(a.hashCode, BrowserDbSettings.fromJson(stored).hashCode);
      expect(BrowserDbSettings(), BrowserDbSettings(extraMembers: {}));
    });

    test('survive the meta setter, save and re-read', () async {
      final format = KdbxFormat(null, null);
      final credentials = Credentials(ProtectedValue.fromString('pw'));
      final file =
          format.create(credentials, 'db', header: KdbxHeader.createV3());
      file.body.meta.customData['KeePassRPC.Config'] =
          (value: stored, lastModified: DateTime.now().toUtc());

      final meta = file.body.meta;
      meta.browserSettings = meta.browserSettings
          .copyWith(defaultMatchAccuracy: MatchAccuracy.Hostname);

      final reread = await format.read(await file.save(), credentials);
      final raw =
          decoded(reread.body.meta.customData['KeePassRPC.Config']!.value);
      expect(raw['futureFlag'], true);
      expect(raw['count'], 3);
      expect(raw['defaultMatchAccuracy'], 'Hostname');
      expect(reread.body.meta.browserSettings.extraMembers.keys.toSet(),
          {'futureFlag', 'nested', 'count'});
    });

    test('are brought in by a merge of a newer copy', () async {
      final format = KdbxFormat(null, null);
      final credentials = Credentials(ProtectedValue.fromString('pw'));
      final a = format.create(credentials, 'db', header: KdbxHeader.createV3());
      final b = await format.read(await a.save(), credentials);

      a.body.meta.customData['KeePassRPC.Config'] = (
        value: stored,
        lastModified: DateTime.now().toUtc().add(const Duration(minutes: 1))
      );
      final a2 = await format.read(await a.save(), credentials);
      b.merge(a2);
      expect(b.body.meta.browserSettings.extraMembers['futureFlag'], true);
      expect(b.body.meta.browserSettings.extraMembers['count'], 3);
    });

    test('KeeVaultEmbeddedConfig keeps unknown members too', () {
      final config = KeeVaultEmbeddedConfig.fromJson(
          '{"version":2,"randomId":"r","addon":{"prefs":{}},'
          '"vault":{"prefs":{}},"newThing":{"a":1}}');
      expect(config.extraMembers, {
        'newThing': {'a': 1}
      });
      final written = decoded(config.copyWith(version: 3).toJson());
      expect(written['newThing'], {'a': 1});
      expect(written['version'], 3);
      expect(KeeVaultEmbeddedConfig.fromJson(config.toJson()), config);
    });
  });
}
