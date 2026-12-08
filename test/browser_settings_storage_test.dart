import 'dart:convert';

import 'package:kdbx/kdbx.dart';
import 'package:test/test.dart';

MatchAccuracy? _urlAccuracy(KdbxEntry entry) =>
    entry.browserSettings.matcherConfigs
        .firstWhere((mc) => mc.matcherType == EntryMatcherType.Url)
        .urlMatchMethod;

void main() {
  final format = KdbxFormat(null, null);
  final credentials = Credentials(ProtectedValue.fromString('pw'));

  KdbxFile newFile() =>
      format.create(credentials, 'db', header: KdbxHeader.createV3());

  Future<KdbxFile> saveAndReread(KdbxFile file) async =>
      format.read(await file.save(), credentials);

  group('corrupt DB-level config reads as the defaults', () {
    const corruptBrowserConfigs = [
      '{not json',
      '[1,2]',
      '{"matchedURLAccuracyOverrides": 5}',
    ];
    for (final corrupt in corruptBrowserConfigs) {
      test('KeePassRPC.Config $corrupt', () async {
        final file = newFile();
        file.body.meta.customData['KeePassRPC.Config'] =
            (value: corrupt, lastModified: DateTime.now().toUtc());

        final settings = file.body.meta.browserSettings;
        expect(settings.defaultMatchAccuracy, MatchAccuracy.Domain);
        expect(settings.version, 3);
        expect(file.body.meta.customData['KeePassRPC.Config']?.value, corrupt,
            reason: 'a read must not overwrite the stored value');

        final reread = await saveAndReread(file);
        expect(reread.body.meta.customData['KeePassRPC.Config']?.value, corrupt,
            reason: 'nor may a save that did not set it');
      });
    }

    for (final corrupt in ['{not json', '[1,2]', '{"addon": 3}']) {
      test('KeeVault.Config $corrupt', () async {
        final file = newFile();
        file.body.meta.customData['KeeVault.Config'] =
            (value: corrupt, lastModified: DateTime.now().toUtc());

        final config = file.body.meta.keeVaultSettings;
        expect(config.version, 1);
        expect(file.body.meta.customData['KeeVault.Config']?.value, corrupt,
            reason: 'a read must not overwrite the stored value');
      });
    }

    test('a setter replaces a corrupt value', () async {
      final file = newFile();
      file.body.meta.customData['KeePassRPC.Config'] =
          (value: '{not json', lastModified: DateTime.now().toUtc());
      expect(file.body.meta.browserSettings.defaultMatchAccuracy,
          MatchAccuracy.Domain);

      file.body.meta.browserSettings =
          BrowserDbSettings(defaultMatchAccuracy: MatchAccuracy.Exact);
      final reread = await saveAndReread(file);
      expect(reread.body.meta.browserSettings.defaultMatchAccuracy,
          MatchAccuracy.Exact);
    });
  });

  group('setters are seen by the next read in the same session', () {
    test('BrowserDbSettings', () {
      final file = newFile();
      expect(file.body.meta.browserSettings.defaultMatchAccuracy,
          MatchAccuracy.Domain);
      file.body.meta.browserSettings =
          BrowserDbSettings(defaultMatchAccuracy: MatchAccuracy.Exact);
      expect(file.body.meta.browserSettings.defaultMatchAccuracy,
          MatchAccuracy.Exact);
    });

    test('KeeVaultEmbeddedConfig', () {
      final file = newFile();
      final before = file.body.meta.keeVaultSettings;
      file.body.meta.keeVaultSettings = KeeVaultEmbeddedConfig(
          version: 7, randomId: 'fixed', addon: {'prefs': {}});
      expect(file.body.meta.keeVaultSettings.version, 7);
      expect(file.body.meta.keeVaultSettings.randomId, 'fixed');
      expect(before.version, 1);
    });

    test('a new entry uses the default match accuracy set after it was read',
        () {
      final file = newFile();
      expect(file.body.meta.browserSettings.defaultMatchAccuracy,
          MatchAccuracy.Domain);
      file.body.meta.browserSettings =
          BrowserDbSettings(defaultMatchAccuracy: MatchAccuracy.Hostname);

      final entry = KdbxEntry.create(file, file.body.rootGroup);
      expect(_urlAccuracy(entry), MatchAccuracy.Hostname);
    });
  });

  group('entry KPRPC JSON', () {
    // Each test reads the entry from a saved file, so nothing is cached.
    Future<KdbxEntry> savedEntry({String? v2, String? v1}) async {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      if (v1 != null) {
        entry.setString(KdbxKey('KPRPC JSON'), ProtectedValue.fromString(v1));
      }
      if (v2 != null) {
        entry.setCustomData('KPRPC JSON', v2);
      }
      final reread = await saveAndReread(file);
      return reread.body.rootGroup.entries.values.single;
    }

    final validV1 = jsonEncode({
      'version': 1,
      'hide': true,
      'blockHostnameOnlyMatch': true,
      'altURLs': ['https://alt.example'],
    });

    for (final corrupt in ['', '{not json', '[1,2]', '{"altUrls": 5}']) {
      test(
          'corrupt v2 ${jsonEncode(corrupt)} with no v1 reads as the default '
          'and is not rewritten', () async {
        final entry = await savedEntry(v2: corrupt);

        expect(_urlAccuracy(entry), isNull,
            reason:
                'the default has no url match method for Domain, as in KeePassRPC');
        expect(entry.browserSettings.includeUrls, isEmpty);
        expect(entry.browserSettings.fields, hasLength(2));
        expect(entry.getCustomData('KPRPC JSON'), corrupt);
      });

      test('corrupt v2 ${jsonEncode(corrupt)} falls back to the v1 string',
          () async {
        final entry = await savedEntry(v2: corrupt, v1: validV1);

        final settings = entry.browserSettings;
        expect(_urlAccuracy(entry), MatchAccuracy.Exact);
        expect(settings.includeUrls, ['https://alt.example']);
        expect(
            settings.matcherConfigs
                .any((m) => m.matcherType == EntryMatcherType.Hide),
            isTrue);
        expect(entry.getCustomData('KPRPC JSON'), corrupt);
        expect(entry.getString(KdbxKey('KPRPC JSON'))?.getText(), validV1);
      });
    }

    test('a valid v2 is used instead of the v1 string', () async {
      final entry = await savedEntry(
          v2: '{"version":2,"altUrls":["https://v2.example"],'
              '"matcherConfigs":[{"matcherType":"Url"}]}',
          v1: validV1);

      expect(entry.browserSettings.includeUrls, ['https://v2.example']);
      expect(_urlAccuracy(entry), isNot(MatchAccuracy.Exact));
    });

    test('corrupt v2 and corrupt v1 read as the default', () async {
      final entry = await savedEntry(v2: '{not json', v1: '[oops');

      expect(_urlAccuracy(entry), isNull,
          reason:
              'the default has no url match method for Domain, as in KeePassRPC');
      expect(entry.browserSettings.includeUrls, isEmpty);
    });

    test('a corrupt v1 string reads as the default and is not rewritten',
        () async {
      final entry = await savedEntry(v1: '[oops');

      expect(_urlAccuracy(entry), isNull,
          reason:
              'the default has no url match method for Domain, as in KeePassRPC');
      expect(entry.getString(KdbxKey('KPRPC JSON'))?.getText(), '[oops');
    });

    group('direct changes are seen by the next read', () {
      const v2 = '{"version":2,"altUrls":["https://v2.example"],'
          '"matcherConfigs":[{"matcherType":"Url"}]}';
      final key = KdbxKey('KPRPC JSON');

      // The read before each change fills the cache.
      KdbxEntry cachedEntry() {
        final file = newFile();
        final entry = KdbxEntry.create(file, file.body.rootGroup);
        file.body.rootGroup.addEntry(entry);
        expect(entry.browserSettings.includeUrls, isEmpty);
        return entry;
      }

      test('setCustomData, including removal', () {
        final entry = cachedEntry();
        entry.setCustomData('KPRPC JSON', v2);
        expect(entry.browserSettings.includeUrls, ['https://v2.example']);

        entry.setCustomData('KPRPC JSON', null);
        expect(entry.browserSettings.includeUrls, isEmpty);
      });

      test('setString and removeString', () {
        final entry = cachedEntry();
        entry.setString(key, ProtectedValue.fromString(validV1));
        expect(entry.browserSettings.includeUrls, ['https://alt.example']);

        entry.removeString(key);
        expect(entry.browserSettings.includeUrls, isEmpty);
      });

      test('setString with a key in a different case', () {
        final entry = cachedEntry();
        entry.setString(key, ProtectedValue.fromString(validV1));
        expect(entry.browserSettings.includeUrls, ['https://alt.example']);

        entry.setString(
            KdbxKey('kprpc json'),
            ProtectedValue.fromString(
                '{"version":1,"altURLs":["https://other.example"]}'));
        expect(entry.browserSettings.includeUrls, ['https://other.example']);
      });

      test('renameKey to and from KPRPC JSON', () {
        final entry = cachedEntry();
        final other = KdbxKey('Other');
        entry.setString(other, ProtectedValue.fromString(validV1));
        expect(entry.browserSettings.includeUrls, isEmpty);

        entry.renameKey(other, key);
        expect(entry.browserSettings.includeUrls, ['https://alt.example']);

        entry.renameKey(key, other);
        expect(entry.browserSettings.includeUrls, isEmpty);
      });
    });

    test('changes to other values keep edits that are not stored yet', () {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      entry.browserSettings.includeUrls = ['https://edit.example'];

      entry.setString(KdbxKeyCommon.USER_NAME, PlainValue('user'));
      entry.setCustomData('Other', 'value');
      entry.browserSettings = entry.browserSettings;

      expect(entry.browserSettings.includeUrls, ['https://edit.example']);
      expect(
          entry.getCustomData('KPRPC JSON'), contains('https://edit.example'));
    });

    test('an entry with a pattern Dart cannot compile reads after a save',
        () async {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      entry.browserSettings = BrowserEntrySettings(
        includeUrls: [UnparsableRegExp('(?i)foo'), 'https://a.example'],
        excludeUrls: [UnparsableRegExp('[')],
        matcherConfigs: [
          EntryMatcherConfig.forDefaultUrlMatchBehaviour(MatchAccuracy.Domain)
        ],
      );

      final reread = await saveAndReread(file);
      final settings =
          reread.body.rootGroup.entries.values.single.browserSettings;
      expect(settings.includeUrls,
          ['https://a.example', UnparsableRegExp('(?i)foo')]);
      expect(settings.excludeUrls, [UnparsableRegExp('[')]);
    });

    test('unknown members survive a save and re-read', () async {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      entry.browserSettings = BrowserEntrySettings.fromJson(
          '{"version":2,"futureTop":{"a":1},"matcherConfigs":[{"matcherType":"Url","futureMatcher":"x"}]}',
          minimumMatchAccuracy: MatchAccuracy.Domain);

      final reread = await saveAndReread(file);
      final json = jsonDecode(reread.body.rootGroup.entries.values.single
          .getCustomData('KPRPC JSON')!) as Map<String, dynamic>;
      expect(json['futureTop'], {'a': 1});
      expect(json['matcherConfigs'][0]['futureMatcher'], 'x');
    });
  });
}
