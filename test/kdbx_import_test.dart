import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:kdbx/kdbx.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

import 'internal/test_utils.dart';
import 'kdbx_binaries_test.dart';

void main() {
  TestUtil.setupLogging();
  var now = DateTime.fromMillisecondsSinceEpoch(0);

  final fakeClock = Clock(() => now);
  void proceedSeconds(int seconds) {
    now = now.add(Duration(seconds: seconds));
  }

  setUp(() {
    now = DateTime.fromMillisecondsSinceEpoch(0);
  });

  group('Simple imports', () {
    test(
      'Noop import',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = TestUtil.createEmptyFile();

        file.import(file2);
        expect(file.body.rootGroup.getAllEntries(), hasLength(2));
        expect(file.body.rootGroup.getAllGroups(), hasLength(3));
      }),
    );
    test(
      'Import with a custom group name returns the new group',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = await TestUtil.createSimpleFile(proceedSeconds);

        final group = file.import(file2, groupName: 'Imported from Test');
        expect(group.name.get(), 'Imported from Test');
        expect(group.parent, file.body.rootGroup);
        expect(group.getAllEntries(), hasLength(2));
      }),
    );
    test(
      'Import without a group name keeps the default name',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = TestUtil.createEmptyFile();

        final group = file.import(file2);
        expect(group.name.get(), startsWith('Imported at '));
      }),
    );
    test(
      'Simple import',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = await TestUtil.createSimpleFile(proceedSeconds);

        file.import(file2);
        expect(file.body.rootGroup.getAllEntries(), hasLength(4));
        expect(file.body.rootGroup.getAllGroups(), hasLength(4));
      }),
    );
    test(
      'Simple import v3.1',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = await TestUtil.createSimpleFileV3(proceedSeconds);

        file.import(file2);
        expect(file.body.rootGroup.getAllEntries(), hasLength(4));
        expect(file.body.rootGroup.getAllGroups(), hasLength(4));
      }),
    );
    test(
      'Simple import v4 with Argon2id',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = await TestUtil.createSimpleFileV4Argon2Id(proceedSeconds);

        file.import(file2);
        expect(file.body.rootGroup.getAllEntries(), hasLength(4));
        expect(file.body.rootGroup.getAllGroups(), hasLength(4));
      }),
    );
    test(
      'Imports entries with history correctly',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = await TestUtil.createFileWithHistory(proceedSeconds);
        final sourceEntry = file2.body.rootGroup.entries.values.elementAt(0);
        file.import(file2);
        final importedGroup = file.body.rootGroup.groups.values.elementAt(1);
        final importedEntry = importedGroup.entries.values.elementAt(0);
        expect(file.body.rootGroup.getAllEntries(), hasLength(3));
        expect(file.body.rootGroup.getAllGroups(), hasLength(3));
        expect(importedEntry.getString(KdbxKeyCommon.USER_NAME)?.getText(),
            'test3');
        expect(importedEntry.uuid, isNot(equals(sourceEntry.uuid)));
        expect(importedEntry.history, isNotEmpty);
        expect(importedEntry.history.map((h) => h.uuid),
            everyElement(importedEntry.uuid));
      }),
    );

    test(
      'Imports entry in bin correctly',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 =
            await TestUtil.createFileWithRecycledEntry(proceedSeconds);
        file.import(file2);
        final importedGroup = file.body.rootGroup.groups.values.elementAt(1);
        final importedBinGroup = file.body.rootGroup
            .getAllGroups()
            .values
            .firstWhere((g) => g.name.get() == 'Imported bin');
        expect(importedGroup.entries.values.isEmpty, isTrue);
        expect(importedBinGroup.entries, hasLength(1));
        expect(file.body.rootGroup.getAllEntries(), hasLength(4));
        expect(file.body.rootGroup.getAllGroups(),
            hasLength(5)); // Includes "Imported bin"
      }),
    );

    test(
      'when entry with a binary is imported, results in file with that binary included in the header',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createRealFile(proceedSeconds);
        final file2 = await TestUtil.createRealFileWithBinary(proceedSeconds);
        expect(file.ctx.binariesIterable.length, 0);
        file.import(file2);
        final importedGroup = file.body.rootGroup.groups.values.last;
        final importedEntry = importedGroup.entries.values.last;
        expect(file.ctx.binariesIterable.length, 1);
        expect(file.body.rootGroup.getAllEntries(), hasLength(5));
        expect(file.ctx.binariesIterable.first.value,
            Uint8List.fromList([1, 2, 3]));
        expectBinary(importedEntry, 'testBin1', hasLength(3));
      }),
    );
  });

  /// History items must have their entry's UUID: KeePass and Kee Vault 1 give
  /// the entry the UUID of a history item that is restored.
  group('History item UUIDs', () {
    List<String> historyUuidsInXml(KdbxEntry entry) => entry
        .toXml()
        .findElements('History')
        .single
        .findElements('Entry')
        .map((e) => e.findElements('UUID').single.innerText)
        .toList();

    /// [entry] as earlier versions saved it after an import: each history
    /// item with a UUID other than the entry's.
    KdbxEntry withStaleHistoryUuids(KdbxEntry entry) {
      final el = entry.toXml();
      for (final item
          in el.findElements('History').single.findElements('Entry')) {
        item.findElements('UUID').single.innerText = KdbxUuid.random().uuid;
      }
      return KdbxEntry.read(entry.ctx, entry.parent, el);
    }

    test(
      'an import gives the history of an entry its new UUID and keeps its content and times',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = await TestUtil.createFileWithHistory(proceedSeconds);
        final source = file2.body.rootGroup.entries.values.single;
        final group = file.import(file2, groupName: 'Imported');
        final entry = (await TestUtil.saveAndRead(file))
            .body
            .rootGroup
            .getAllEntries()
            .values
            .singleWhere((e) => e.parent.name.get() == 'Imported');
        expect(group.entries, hasLength(1));
        expect(entry.uuid, isNot(source.uuid));
        expect(entry.history.map((h) => h.uuid), everyElement(entry.uuid));
        expect(
            entry.history
                .map((h) => h.getString(KdbxKeyCommon.USER_NAME)?.getText()),
            source.history
                .map((h) => h.getString(KdbxKeyCommon.USER_NAME)?.getText()));
        expect(entry.history.map((h) => h.times.lastModificationTime.get()),
            source.history.map((h) => h.times.lastModificationTime.get()));
      }),
    );

    test(
      'importInSlices gives the history of an entry its new UUID',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createSimpleFile(proceedSeconds);
        final file2 = await TestUtil.createFileWithHistory(proceedSeconds);
        final group = await file.importInSlices(file2, groupName: 'Imported');
        final entry = group.entries.values.single;
        expect(entry.history, isNotEmpty);
        expect(entry.history.map((h) => h.uuid), everyElement(entry.uuid));
      }),
    );

    test(
      'a history item saved with another UUID is written with its entry\'s UUID, unchanged otherwise',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createFileWithHistory(proceedSeconds);
        final good = file.body.rootGroup.entries.values.single;
        final stale = withStaleHistoryUuids(good);
        expect(stale.history, hasLength(2));
        expect(
            stale.history.map((h) => h.uuid), everyElement(isNot(good.uuid)));
        expect(stale.isDirty, isFalse);

        expect(historyUuidsInXml(stale), everyElement(good.uuid.uuid));
        // Nothing else differs from the entry as it was before
        expect(stale.toXml().toXmlString(), good.toXml().toXmlString());
      }),
    );

    test(
      'history merged in from a copy with other UUIDs gets the entry\'s UUID',
      () async => await withClock(fakeClock, () async {
        final file = await TestUtil.createFileWithHistory(proceedSeconds);
        final entry = file.body.rootGroup.entries.values.single;
        final stale = withStaleHistoryUuids(entry);
        final older = entry.history.removeAt(0);
        expect(entry.history, hasLength(1));

        entry.mergeEntryHistory(
            MergeContext(objectIndex: {}, deletedObjects: {}),
            entry.history,
            stale.history);
        expect(entry.history, hasLength(2));
        expect(entry.history.map((h) => h.uuid), everyElement(entry.uuid));
        expect(entry.history.first.times.lastModificationTime.get(),
            older.times.lastModificationTime.get());
      }),
    );
  });
}
