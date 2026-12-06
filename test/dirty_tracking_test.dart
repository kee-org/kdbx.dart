import 'package:kdbx/kdbx.dart';
import 'package:test/test.dart';

import 'internal/test_utils.dart';

void main() {
  TestUtil.setupLogging();

  KdbxEntry addEntry(KdbxFile file, String title) {
    final entry = KdbxEntry.create(file, file.body.rootGroup);
    file.body.rootGroup.addEntry(entry);
    entry.setString(KdbxKeyCommon.TITLE, PlainValue(title));
    return entry;
  }

  group('dirtyObjectsChanged', () {
    test('tells listeners once for all the changes made at the same time', () async {
      final file = TestUtil.createEmptyFile();
      final events = <Set<KdbxObject>>[];
      final subscription = file.dirtyObjectsChanged.listen(events.add);
      final entries = [for (var i = 0; i < 100; i++) addEntry(file, 'Entry $i')];
      await pumpEventQueue();
      expect(events, hasLength(1));
      expect(events.single, containsAll(entries));
      expect(events.single, file.dirtyObjects);

      file.onSaved();
      await pumpEventQueue();
      expect(events, hasLength(2));
      expect(events.last, isEmpty);
      await subscription.cancel();
    });

    test('the set a listener gets does not change afterwards', () async {
      final file = TestUtil.createEmptyFile();
      final events = <Set<KdbxObject>>[];
      final subscription = file.dirtyObjectsChanged.listen(events.add);
      final first = addEntry(file, 'First');
      await pumpEventQueue();
      addEntry(file, 'Second');
      await pumpEventQueue();
      expect(events, hasLength(2));
      expect(events.first, contains(first));
      expect(events.first, hasLength(file.dirtyObjects.length - 1));
      await subscription.cancel();
    });
  });

  group('saving', () {
    test('marks everything that it saved as clean', () async {
      final file = TestUtil.createEmptyFile();
      addEntry(file, 'Entry');
      expect(file.isDirty, isTrue);
      await file.save();
      expect(file.isDirty, isFalse);
    });

    test('keeps the objects changed after it wrote the XML dirty', () {
      final file = TestUtil.createEmptyFile();
      final savedEntry = addEntry(file, 'Saved');
      final laterEntry = addEntry(file, 'Later');
      file.onSaved();

      savedEntry.setString(KdbxKeyCommon.USER_NAME, PlainValue('before'));
      file.beginSave();
      // ... the XML is written here; then, while the save waits for compression or key derivation:
      laterEntry.setString(KdbxKeyCommon.USER_NAME, PlainValue('during'));
      file.endSave(saved: true);

      expect(file.dirtyObjects, {laterEntry});
    });

    test('a failed save leaves every change dirty', () {
      final file = TestUtil.createEmptyFile();
      final entry = addEntry(file, 'Entry');
      file.beginSave();
      file.endSave(saved: false);
      expect(file.dirtyObjects, contains(entry));

      // and the next save starts afresh
      file.beginSave();
      file.endSave(saved: true);
      expect(file.dirtyObjects, isEmpty);
    });

    for (final (version, create) in [
      ('KDBX 3', () => TestUtil.createEmptyFileWithCredentialsV3(Credentials(ProtectedValue.fromString('asdf')))),
      ('KDBX 4', TestUtil.createEmptyFile),
    ]) {
      test('$version: a change made at any time while saving is either saved or still dirty', () async {
        final file = create();
        final entry = addEntry(file, 'Entry');
        var done = false;
        var latest = '';
        final saving = file.save().whenComplete(() => done = true);
        // Change the entry at every step of the save, on microtasks and on later events alike
        for (var i = 0; !done; i++) {
          latest = 'change $i';
          entry.setString(KdbxKeyCommon.USER_NAME, PlainValue(latest));
          await (i.isEven ? Future<void>.microtask(() {}) : Future<void>.delayed(Duration.zero));
        }
        final saved = await TestUtil.readKdbxFileBytes(await saving);
        final savedUserName = saved.body.rootGroup.entries.values.single.getString(KdbxKeyCommon.USER_NAME)?.getText();
        if (savedUserName != latest) {
          expect(file.dirtyObjects, contains(entry), reason: 'saved "$savedUserName", latest "$latest"');
        }
      });
    }
  });
}
