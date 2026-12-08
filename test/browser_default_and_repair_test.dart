import 'dart:convert';
import 'dart:typed_data';

import 'package:kdbx/kdbx.dart';
import 'package:test/test.dart';

import 'internal/test_utils.dart';

/// The fields KeePassRPC's default configuration has (EntryConfigv1.ConvertToV2).
void expectDefaultFields(Map<String, dynamic> json) {
  final fields = (json['fields'] as List<dynamic>).cast<Map<String, dynamic>>();
  expect(fields, hasLength(2));
  final userName = fields.firstWhere((f) => f['valuePath'] == 'UserName');
  final password = fields.firstWhere((f) => f['valuePath'] == 'Password');
  expect(userName['type'], FieldType.Text.name);
  expect(password['type'], FieldType.Password.name);
  expect((userName['matcherConfigs'] as List<dynamic>).single['matcherType'],
      FieldMatcherType.UsernameDefaultHeuristic.name);
  expect((password['matcherConfigs'] as List<dynamic>).single['matcherType'],
      FieldMatcherType.PasswordDefaultHeuristic.name);
  expect(json['authenticationMethods'], ['password']);
}

void main() {
  TestUtil.setupLogging();

  final format = KdbxFormat(null, null);
  final credentials = Credentials(ProtectedValue.fromString('pw'));

  KdbxFile newFile() =>
      format.create(credentials, 'db', header: KdbxHeader.createV3());

  Map<String, dynamic> storedV2(KdbxEntry entry) =>
      jsonDecode(entry.getCustomData('KPRPC JSON')!) as Map<String, dynamic>;

  group('default browser configuration', () {
    test('a new entry stored through the setter has the default fields', () {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);

      entry.browserSettings = entry.browserSettings;

      expectDefaultFields(storedV2(entry));
    });

    test('defaultFor matches the v1 conversion', () {
      final settings = BrowserEntrySettings.defaultFor(MatchAccuracy.Domain);
      expect(settings.fields, hasLength(2));
      expect(settings.authenticationMethods, ['password']);
      final url = settings.matcherConfigs
          .firstWhere((mc) => mc.matcherType == EntryMatcherType.Url);
      expect(url.urlMatchMethod, isNull,
          reason: 'Domain is absent, as in KeePassRPC');
    });

    test(
        'an entry with no KPRPC JSON reads the defaults and stores them on add',
        () async {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      entry.setString(KdbxKeyCommon.TITLE, PlainValue('no config'));
      final reread = await format.read(await file.save(), credentials);
      final stored = reread.body.rootGroup.entries.values.single;
      expect(stored.getCustomData('KPRPC JSON'), isNull);

      expect(stored.browserSettings.fields, hasLength(2));

      stored.addAndroidPackageName('x');

      expectDefaultFields(storedV2(stored));
    });
  });

  group('repairBrowserSettings', () {
    const brokenJson = '{"version":2,"matcherConfigs":[],"fields":[]}';

    test(
        'on a clean entry in a clean file: stores the repair without history or dirty state',
        () async {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      entry.browserSettings = BrowserEntrySettings.fromJson(brokenJson,
          minimumMatchAccuracy: MatchAccuracy.Domain);
      entry.times.lastModificationTime.set(DateTime.utc(2001));
      await file.save();
      expect(file.isDirty, isFalse);
      expect(entry.isDirty, isFalse);
      final historyBefore = entry.history.length;

      final repaired = BrowserEntrySettings.defaultFor(MatchAccuracy.Domain);
      entry.repairBrowserSettings(repaired);

      expectDefaultFields(storedV2(entry));
      final v1 = entry.getString(KdbxKey('KPRPC JSON'))!.getText();
      expect(v1, repaired.convertToV1().toJson());
      expect(entry.history, hasLength(historyBefore),
          reason: 'a repair adds no history entry');
      expect(file.isDirty, isFalse);
      expect(entry.isDirty, isFalse);
      expect(
          entry.times.lastModificationTime.get()!.isAfter(DateTime.utc(2001)),
          isTrue);

      final reread = (await format.read(await file.save(), credentials))
          .body
          .rootGroup
          .entries
          .values
          .single;
      expectDefaultFields(jsonDecode(reread.getCustomData('KPRPC JSON')!)
          as Map<String, dynamic>);
    });

    test('on an already dirty file the file stays dirty', () async {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      entry.browserSettings = BrowserEntrySettings.fromJson(brokenJson,
          minimumMatchAccuracy: MatchAccuracy.Domain);
      await file.save();

      final other = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(other);
      other.setString(KdbxKeyCommon.TITLE, PlainValue('edited'));
      expect(file.isDirty, isTrue);
      final historyBefore = entry.history.length;

      entry.repairBrowserSettings(
          BrowserEntrySettings.defaultFor(MatchAccuracy.Domain));

      expect(file.isDirty, isTrue);
      expect(file.dirtyObjects, contains(other));
      expect(file.dirtyObjects, isNot(contains(entry)));
      expect(entry.history, hasLength(historyBefore));
      expectDefaultFields(storedV2(entry));
    });
  });

  group('repair is the same on every copy of the vault', () {
    const brokenJson = '{"version":2,"matcherConfigs":[],"fields":[]}';

    /// A file with one broken entry, last modified in 2001, as saved bytes.
    Future<Uint8List> brokenFileBytes() async {
      final file = newFile();
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      entry.setString(KdbxKeyCommon.TITLE, PlainValue('broken'));
      entry.browserSettings = BrowserEntrySettings.fromJson(brokenJson,
          minimumMatchAccuracy: MatchAccuracy.Domain);
      entry.times.lastModificationTime.set(DateTime.utc(2001));
      return file.save();
    }

    KdbxEntry onlyEntry(KdbxFile file) =>
        file.body.rootGroup.entries.values.single;

    void repair(KdbxFile file) => onlyEntry(file).repairBrowserSettings(
        BrowserEntrySettings.defaultFor(MatchAccuracy.Domain));

    void expectRepairedConfig(KdbxEntry entry) {
      expectDefaultFields(jsonDecode(entry.getCustomData('KPRPC JSON')!)
          as Map<String, dynamic>);
    }

    test('the repair sets the time to the original plus exactly one second',
        () async {
      final file = await format.read(await brokenFileBytes(), credentials);
      final entry = onlyEntry(file);
      expect(entry.times.lastModificationTime.get(), DateTime.utc(2001));

      repair(file);

      expect(entry.times.lastModificationTime.get(),
          DateTime.utc(2001, 1, 1, 0, 0, 1));
    });

    test(
        'two copies repaired separately merge with no change, no history and a clean file',
        () async {
      final bytes = await brokenFileBytes();
      final local = await format.read(bytes, credentials);
      final remote = await format.read(bytes, credentials);
      repair(local);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      repair(remote);
      expect(onlyEntry(local).times.lastModificationTime.get(),
          onlyEntry(remote).times.lastModificationTime.get());

      final ctx = local.merge(remote);

      expect(ctx.changes, isEmpty);
      expect(ctx.deletedObjects, isEmpty);
      expect(onlyEntry(local).history, isEmpty);
      expect(local.isDirty, isFalse);
      expect(onlyEntry(local).isDirty, isFalse);
    });

    test(
        'a repaired copy and an unrepaired copy merge to the repaired config in both directions',
        () async {
      final bytes = await brokenFileBytes();

      final unrepairedTarget = await format.read(bytes, credentials);
      final repairedOther = await format.read(bytes, credentials);
      repair(repairedOther);
      unrepairedTarget.merge(repairedOther);
      expectRepairedConfig(onlyEntry(unrepairedTarget));
      expect(onlyEntry(unrepairedTarget).times.lastModificationTime.get(),
          DateTime.utc(2001, 1, 1, 0, 0, 1));

      final repairedTarget = await format.read(bytes, credentials);
      repair(repairedTarget);
      final unrepairedOther = await format.read(bytes, credentials);
      repairedTarget.merge(unrepairedOther);
      expectRepairedConfig(onlyEntry(repairedTarget));
    });
  });
}
