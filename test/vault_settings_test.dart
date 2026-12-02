import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:kdbx/kdbx.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

import 'internal/test_utils.dart';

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

  final keyNotes = KdbxKey('Notes');

  /// Creates an entry with one history item for each of [noteSizes] (the
  /// entry's current value gets a final extra size of 1 so it is not the same
  /// as the last history item). Returns the entry; `history[i]` has notes of
  /// length `noteSizes[i]`.
  Future<KdbxEntry> createEntryWithHistory(
      KdbxFile file, List<int> noteSizes) async {
    final entry =
        TestUtil.createEntry(file, file.body.rootGroup, 'user', 'pass');
    var i = 0;
    String notes(int size) => String.fromCharCode(0x61 + (i++ % 26)) * size;
    entry.setString(keyNotes, PlainValue(notes(noteSizes.first)));
    await file.save();
    for (final size in [...noteSizes.skip(1), 1]) {
      entry.setString(keyNotes, PlainValue(notes(size)));
      await file.save();
    }
    expect(entry.history, hasLength(noteSizes.length));
    return entry;
  }

  List<int> historySizes(KdbxEntry entry) =>
      entry.history.map((h) => h.approximateSizeInBytes).toList();

  int historyNotesLength(KdbxEntry h) =>
      h.getString(keyNotes)!.getText().length;

  group('recycle bin disabled', () {
    test('deleteEntry deletes permanently', () async {
      final file = TestUtil.createEmptyFile();
      file.body.meta.recycleBinEnabled.set(false);
      final root = file.body.rootGroup;
      final entry = TestUtil.createEntry(file, root, 'foo', 'bar');
      final uuid = entry.uuid;

      file.deleteEntry(entry);

      expect(root.entries, isEmpty);
      expect(root.getAllEntries(), isEmpty);
      expect(file.recycleBin, isNull);
      expect(root.groups, isEmpty);
      expect(file.body.meta.recycleBinUUID.get(), isNull);
      expect(file.body.meta.recycleBinEnabled.get(), false);
      expect(file.body.deletedObjects.map((d) => d.uuid), [uuid]);

      final reloaded = await TestUtil.saveAndRead(file);
      expect(reloaded.body.rootGroup.getAllEntries(), isEmpty);
      expect(reloaded.body.rootGroup.groups, isEmpty);
      expect(reloaded.body.deletedObjects.map((d) => d.uuid), [uuid]);
    });

    test('deleteGroup deletes permanently, including contents', () async {
      final file = TestUtil.createEmptyFile();
      file.body.meta.recycleBinEnabled.set(false);
      final root = file.body.rootGroup;
      final group = file.createGroup(parent: root, name: 'g');
      final sub = file.createGroup(parent: group, name: 'sub');
      final e1 = TestUtil.createEntry(file, group, 'a', 'b');
      final e2 = TestUtil.createEntry(file, sub, 'c', 'd');

      file.deleteGroup(group);

      expect(root.groups, isEmpty);
      expect(root.getAllEntries(), isEmpty);
      expect(file.recycleBin, isNull);
      expect(file.body.meta.recycleBinUUID.get(), isNull);
      expect(file.body.deletedObjects.map((d) => d.uuid).toSet(),
          {group.uuid, sub.uuid, e1.uuid, e2.uuid});
    });

    test('emptyGroup deletes permanently', () {
      final file = TestUtil.createEmptyFile();
      file.body.meta.recycleBinEnabled.set(false);
      final group = file.createGroup(parent: file.body.rootGroup, name: 'g');
      TestUtil.createEntry(file, group, 'a', 'b');
      file.createGroup(parent: group, name: 'sub');

      file.emptyGroup(group);

      expect(group.entries, isEmpty);
      expect(group.groups, isEmpty);
      expect(file.recycleBin, isNull);
      expect(file.body.deletedObjects, hasLength(2));
    });

    test('explicit permenant argument still works with the bin enabled', () {
      final file = TestUtil.createEmptyFile();
      file.body.meta.recycleBinEnabled.set(true);
      final entry =
          TestUtil.createEntry(file, file.body.rootGroup, 'foo', 'bar');
      file.deleteEntry(entry, true);
      expect(file.body.rootGroup.getAllEntries(), isEmpty);
      expect(file.recycleBin, isNull);
      expect(file.body.deletedObjects, hasLength(1));
    });
  });

  group('recycle bin enabled or unset', () {
    for (final setting in [null, true]) {
      test('deleteEntry moves to the bin (setting: $setting)', () {
        final file = TestUtil.createEmptyFile();
        if (setting != null) {
          file.body.meta.recycleBinEnabled.set(setting);
        }
        final root = file.body.rootGroup;
        final entry = TestUtil.createEntry(file, root, 'foo', 'bar');

        file.deleteEntry(entry);

        final bin = file.recycleBin!;
        expect(bin.entries.values, [entry]);
        expect(root.getAllEntries(enterRecycleBin: false), isEmpty);
        expect(entry.previousParentGroup.get(), root.uuid);
        expect(file.body.meta.recycleBinEnabled.get(), true);
        expect(file.body.deletedObjects, isEmpty);
      });

      test('deleteGroup moves to the bin (setting: $setting)', () {
        final file = TestUtil.createEmptyFile();
        if (setting != null) {
          file.body.meta.recycleBinEnabled.set(setting);
        }
        final root = file.body.rootGroup;
        final group = file.createGroup(parent: root, name: 'g');
        final entry = TestUtil.createEntry(file, group, 'foo', 'bar');

        file.deleteGroup(group);

        final bin = file.recycleBin!;
        expect(bin.groups.values, [group]);
        expect(group.entries.values, [entry]);
        expect(file.body.deletedObjects, isEmpty);
      });
    }
  });

  group('recycleBinEnabled modification time and merge', () {
    test('changing the setting bumps recycleBinChanged', () async {
      await withClock(fakeClock, () async {
        final file = TestUtil.createEmptyFile();
        final meta = file.body.meta;
        final created = meta.recycleBinChanged.get();

        proceedSeconds(10);
        // not a change
        meta.recycleBinEnabled.set(null);
        expect(meta.recycleBinChanged.get(), created);

        meta.recycleBinEnabled.set(false);
        final changed = meta.recycleBinChanged.get()!;
        expect(changed, now.toUtc());
        expect(changed.isAfter(created!), true);

        proceedSeconds(10);
        // not a change
        meta.recycleBinEnabled.set(false);
        expect(meta.recycleBinChanged.get(), changed);

        meta.recycleBinEnabled.set(true);
        expect(meta.recycleBinChanged.get(), now.toUtc());
      });
    });

    test('a newer disabled setting is merged into another copy', () async {
      await withClock(fakeClock, () async {
        final fileA = TestUtil.createEmptyFile();
        proceedSeconds(10);
        final fileB = await TestUtil.saveAndRead(fileA);
        proceedSeconds(10);

        fileA.body.meta.recycleBinEnabled.set(false);
        final changedAt = now.toUtc();
        proceedSeconds(10);
        final fileA2 = await TestUtil.saveAndRead(fileA);
        proceedSeconds(10);

        expect(fileB.body.meta.recycleBinEnabled.get(), isNot(false));
        fileB.merge(fileA2);
        final meta = fileB.body.meta;
        expect(meta.recycleBinEnabled.get(), false);
        // the merge keeps the timestamp of the change rather than the merge
        expect(meta.recycleBinChanged.get(), changedAt);

        // and deleting in B now deletes permanently
        final entry =
            TestUtil.createEntry(fileB, fileB.body.rootGroup, 'foo', 'bar');
        fileB.deleteEntry(entry);
        expect(fileB.recycleBin, isNull);
        expect(fileB.body.deletedObjects, hasLength(1));
      });
    });

    test('an older setting does not overwrite a newer one', () async {
      await withClock(fakeClock, () async {
        final fileA = TestUtil.createEmptyFile();
        proceedSeconds(10);
        final fileB = await TestUtil.saveAndRead(fileA);
        proceedSeconds(10);
        fileA.body.meta.recycleBinEnabled.set(false);
        proceedSeconds(10);
        fileB.body.meta.recycleBinEnabled.set(true);
        final bChangedAt = now.toUtc();
        proceedSeconds(10);
        final fileA2 = await TestUtil.saveAndRead(fileA);

        fileB.merge(fileA2);
        expect(fileB.body.meta.recycleBinEnabled.get(), true);
        expect(fileB.body.meta.recycleBinChanged.get(), bChangedAt);
      });
    });
  });

  group('history settings modification time and merge', () {
    test('changing historyMaxItems and historyMaxSize bumps settingsChanged',
        () async {
      await withClock(fakeClock, () async {
        final file = TestUtil.createEmptyFile();
        final meta = file.body.meta;
        final created = meta.settingsChanged.get()!;

        proceedSeconds(10);
        // not a change
        meta.historyMaxItems.set(meta.historyMaxItems.get());
        meta.historyMaxSize.set(meta.historyMaxSize.get());
        expect(meta.settingsChanged.get(), created);

        meta.historyMaxItems.set(5);
        expect(meta.settingsChanged.get(), now.toUtc());

        proceedSeconds(10);
        meta.historyMaxSize.set(1000);
        expect(meta.settingsChanged.get(), now.toUtc());

        proceedSeconds(10);
        meta.historyMaxSize.set(1000);
        expect(meta.settingsChanged.get(),
            now.toUtc().subtract(const Duration(seconds: 10)));
      });
    });

    test('newer history settings are merged into another copy', () async {
      await withClock(fakeClock, () async {
        final fileA = TestUtil.createEmptyFile();
        proceedSeconds(10);
        final fileB = await TestUtil.saveAndRead(fileA);
        proceedSeconds(10);

        fileA.body.meta.historyMaxItems.set(7);
        fileA.body.meta.historyMaxSize.set(12345);
        final changedAt = now.toUtc();
        proceedSeconds(10);
        final fileA2 = await TestUtil.saveAndRead(fileA);
        proceedSeconds(10);

        fileB.merge(fileA2);
        final meta = fileB.body.meta;
        expect(meta.historyMaxItems.get(), 7);
        expect(meta.historyMaxSize.get(), 12345);
        expect(meta.settingsChanged.get(), changedAt);
      });
    });

    test('older history settings do not overwrite newer ones', () async {
      await withClock(fakeClock, () async {
        final fileA = TestUtil.createEmptyFile();
        proceedSeconds(10);
        final fileB = await TestUtil.saveAndRead(fileA);
        proceedSeconds(10);
        fileA.body.meta.historyMaxItems.set(7);
        proceedSeconds(10);
        fileB.body.meta.historyMaxItems.set(9);
        final bChangedAt = now.toUtc();
        proceedSeconds(10);
        final fileA2 = await TestUtil.saveAndRead(fileA);

        fileB.merge(fileA2);
        expect(fileB.body.meta.historyMaxItems.get(), 9);
        expect(fileB.body.meta.settingsChanged.get(), bChangedAt);
      });
    });
  });

  group('history item count', () {
    Future<KdbxEntry> fiveItems(KdbxFile file) =>
        createEntryWithHistory(file, [10, 20, 30, 40, 50]);

    test('0 means unlimited (unchanged)', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      file.body.meta.historyMaxItems.set(0);
      file.body.cleanup();
      expect(entry.history, hasLength(5));
    });

    test('negative means unlimited (unchanged)', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      file.body.meta.historyMaxItems.set(-1);
      file.body.cleanup();
      expect(entry.history, hasLength(5));
    });

    test('null means unlimited (unchanged)', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      file.body.meta.historyMaxItems.set(null);
      expect(file.body.meta.historyMaxItems.get(), isNull);
      file.body.cleanup();
      expect(entry.history, hasLength(5));
    });

    test('N keeps the newest N (unchanged)', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      file.body.meta.historyMaxItems.set(2);
      file.body.cleanup();
      expect(entry.history.map(historyNotesLength), [40, 50]);
      // more than there are: no change
      file.body.meta.historyMaxItems.set(10);
      file.body.cleanup();
      expect(entry.history, hasLength(2));
    });
  });

  group('history size', () {
    Future<KdbxEntry> fiveItems(KdbxFile file) =>
        createEntryWithHistory(file, [1000, 1000, 1000, 1000, 1000]);

    test('size of an entry', () {
      final file = TestUtil.createEmptyFile();
      final entry =
          TestUtil.createEntry(file, file.body.rootGroup, 'user', 'pass');
      final base = entry.approximateSizeInBytes;
      expect(base, greaterThanOrEqualTo(KdbxEntry.sizeOverheadBytes));

      // 40 per string, 2 per UTF-16 code unit of key and value
      entry.setString(KdbxKey('abc'), PlainValue('1234'));
      expect(entry.approximateSizeInBytes, base + 40 + (3 + 4) * 2);
      // é and € are one code unit each, 😀 is two
      entry.setString(KdbxKey('abc'), PlainValue('é€😀'));
      expect(entry.approximateSizeInBytes, base + 40 + (3 + 4) * 2);
      // protected values are measured by their plain text
      entry.setString(KdbxKey('abc'), ProtectedValue.fromString('12345'));
      expect(entry.approximateSizeInBytes, base + 40 + (3 + 5) * 2);
      entry.removeString(KdbxKey('abc'));
      expect(entry.approximateSizeInBytes, base);

      // binaries: 65 each, 2 per key code unit, 1 per content byte
      entry.createBinary(
          isProtected: true, name: 'f.bin', bytes: Uint8List(100));
      expect(entry.approximateSizeInBytes, base + 65 + 5 * 2 + 100);

      // reading the size changes nothing
      expect(entry.isDirty, isTrue);
      expect(entry.getString(KdbxKey('abc')), isNull);
    });

    test('counts override URL, tags and custom data as KeePass', () {
      final file = TestUtil.createEmptyFile();
      final entry =
          TestUtil.createEntry(file, file.body.rootGroup, 'user', 'pass');
      final base = entry.approximateSizeInBytes;

      entry.overrideURL.set('cmd://x');
      expect(entry.approximateSizeInBytes, base + 7 * 2);

      entry.overrideURL.set(null);
      entry.tags.set(['ab', ' cde ', '']);
      expect(entry.approximateSizeInBytes, base + 2 * 8 + (2 + 3) * 2);

      // a colon does not separate tags in KeePass 2.59
      entry.tags.set(['a:b']);
      expect(entry.approximateSizeInBytes, base + 8 + 3 * 2);

      entry.tags.set(null);
      entry.setCustomData('key', 'value');
      expect(entry.approximateSizeInBytes, base + 16 + (3 + 5) * 2);
    });

    test('counts auto-type as KeePass', () {
      final file = TestUtil.createEmptyFile();
      final root = file.body.rootGroup;
      final source = TestUtil.createEntry(file, root, 'user', 'pass');
      final base =
          KdbxEntry.read(file.ctx, root, source.toXml()).approximateSizeInBytes;
      final el = source.toXml()
        ..children.add(XmlDocument.parse('<AutoType>'
                '<Enabled>True</Enabled>'
                '<DefaultSequence>{TAB}</DefaultSequence>'
                '<Association><Window>Win</Window>'
                '<KeystrokeSequence>{ENTER}</KeystrokeSequence></Association>'
                '<Association><Window>W2</Window>'
                '<KeystrokeSequence></KeystrokeSequence></Association>'
                '</AutoType>')
            .rootElement
            .copy());

      expect(KdbxEntry.read(file.ctx, root, el).approximateSizeInBytes,
          base + 2 * 24 + (5 + 3 + 7 + 2) * 2);
    });

    test('includes history, with 8 bytes for each item', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await createEntryWithHistory(file, [10, 20]);
      final sizes = historySizes(entry);
      final withoutHistory = KdbxEntry.read(
              file.ctx,
              entry.parent,
              entry.toXml()
                ..children.removeWhere(
                  (n) => n is XmlElement && n.name.local == 'History',
                ))
          .approximateSizeInBytes;

      expect(entry.approximateSizeInBytes,
          withoutHistory + 2 * 8 + sizes[0] + sizes[1]);
    });

    test('oldest items are dropped until the history fits', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      final sizes = historySizes(entry);
      expect(sizes.every((s) => s > 1000), true);
      final lastThree = sizes.skip(2).reduce((a, b) => a + b);

      file.body.meta.historyMaxSize.set(lastThree);
      file.body.cleanup();
      expect(entry.history, hasLength(3));
      expect(historySizes(entry), sizes.skip(2));

      // just too small for three: two remain
      file.body.meta.historyMaxSize.set(lastThree - 1);
      file.body.cleanup();
      expect(entry.history, hasLength(2));
      expect(historySizes(entry), sizes.skip(3));
    });

    test('generous limit removes nothing', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      file.body.meta.historyMaxSize.set(1000000);
      file.body.cleanup();
      expect(entry.history, hasLength(5));
    });

    test('the limit applies to each entry separately', () async {
      final file = TestUtil.createEmptyFile();
      final big = await createEntryWithHistory(file, [1000, 1000, 1000]);
      final small = await createEntryWithHistory(file, [10, 10, 10]);
      final smallTotal = historySizes(small).reduce((a, b) => a + b);
      final bigSizes = historySizes(big);
      expect(smallTotal, lessThan(bigSizes.first * 2));

      file.body.meta.historyMaxSize.set(smallTotal);
      file.body.cleanup();
      expect(small.history, hasLength(3));
      expect(big.history, hasLength(1));
    });

    test('is applied after the item count', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      final sizes = historySizes(entry);
      file.body.meta.historyMaxItems.set(4);
      file.body.meta.historyMaxSize.set(sizes.skip(3).reduce((a, b) => a + b));
      file.body.cleanup();
      expect(entry.history, hasLength(2));
    });

    test('the most recent item is kept even if it is too big alone', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      final last = entry.history.last;

      file.body.meta.historyMaxSize.set(10);
      file.body.cleanup();
      expect(entry.history, [last]);
      // stable
      file.body.cleanup();
      expect(entry.history, [last]);
    });

    test('0 keeps only the most recent item', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      final last = entry.history.last;
      file.body.meta.historyMaxSize.set(0);
      file.body.cleanup();
      expect(entry.history, [last]);
    });

    test('an oversized item is removed once a newer item exists', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await createEntryWithHistory(file, [1000, 1000]);
      file.body.meta.historyMaxSize.set(500);
      // save runs the cleanup
      entry.setString(keyNotes, PlainValue('changed'));
      await file.save();
      // history was [1000, 1000, <state before 'changed' (1 char)>]
      expect(entry.history, hasLength(1));
      expect(historyNotesLength(entry.history.single), 1);
      final remaining = entry.history.single;

      // and with a single oversized item there is no removal at all
      final big = TestUtil.createEntry(file, file.body.rootGroup, 'u', 'p');
      big.setString(keyNotes, PlainValue('x' * 2000));
      await file.save();
      big.setString(keyNotes, PlainValue('y'));
      await file.save();
      expect(big.history, hasLength(1));
      expect(historyNotesLength(big.history.single), 2000);
      big.setString(keyNotes, PlainValue('z'));
      await file.save();
      expect(big.history, hasLength(1));
      expect(historyNotesLength(big.history.single), 1);
      expect(entry.history, [remaining]);
    });

    test('negative and null mean unlimited', () async {
      final file = TestUtil.createEmptyFile();
      final entry = await fiveItems(file);
      file.body.meta.historyMaxSize.set(-1);
      file.body.cleanup();
      expect(entry.history, hasLength(5));
      file.body.meta.historyMaxSize.set(-100);
      file.body.cleanup();
      expect(entry.history, hasLength(5));
      file.body.meta.historyMaxSize.set(null);
      expect(file.body.meta.historyMaxSize.get(), isNull);
      file.body.cleanup();
      expect(entry.history, hasLength(5));
    });

    test('trimmed history is saved and binaries of removed items are dropped',
        () async {
      final file = TestUtil.createEmptyFile();
      final entry =
          TestUtil.createEntry(file, file.body.rootGroup, 'user', 'pass');
      final binary = entry.createBinary(
          isProtected: false, name: 'big.bin', bytes: Uint8List(5000));
      await file.save();
      // history item 0 has the attachment
      entry.setString(keyNotes, PlainValue('a'));
      entry.removeBinary(KdbxKey('big.bin'));
      await file.save();
      expect(entry.history, hasLength(1));
      expect(entry.history.single.binaryEntries.single.value, binary);
      expect(file.ctx.binariesIterable, hasLength(1));

      // a newer history item pushes out the large one
      file.body.meta.historyMaxSize.set(1000);
      entry.setString(keyNotes, PlainValue('b'));
      final reloaded = await TestUtil.saveAndRead(file);

      expect(entry.history, hasLength(1));
      expect(entry.history.single.binaryEntries, isEmpty);
      expect(file.ctx.binariesIterable, isEmpty);
      final reloadedEntry = reloaded.body.rootGroup.entries.values.single;
      expect(reloadedEntry.history, hasLength(1));
      expect(reloaded.ctx.binariesIterable, isEmpty);
    });
  });

  test('BrowserDbSettings.fromMap defaults match the constructor', () {
    expect(BrowserDbSettings.fromMap(<String, dynamic>{}), BrowserDbSettings());
    expect(
        BrowserDbSettings.fromMap(
                <String, dynamic>{'defaultPlaceholderHandling': 'Enabled'})
            .defaultPlaceholderHandling,
        'Enabled');
  });
}
