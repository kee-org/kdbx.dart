import 'dart:convert';
import 'dart:typed_data';

import 'package:kdbx/kdbx.dart';
import 'package:logging/logging.dart';
import 'package:logging_appenders/logging_appenders.dart';
import 'package:test/test.dart';

import 'internal/test_utils.dart';

void expectBinary(KdbxEntry entry, String key, dynamic matcher) {
  final binaries = entry.binaryEntries;
  expect(binaries, hasLength(1));
  final binary = binaries.first;
  expect(binary.key.key, key);
  expect(binary.value.value, matcher);
}

Future<void> _testAddNewAttachment(String filePath) async {
  final saved = await (() async {
    final f = await TestUtil.readKdbxFile(filePath);
    final entry = KdbxEntry.create(f, f.body.rootGroup);
    entry.label = 'addattachment';
    f.body.rootGroup.addEntry(entry);
    expect(entry.binaryEntries, hasLength(0));
    entry.createBinary(
        isProtected: false, name: 'test.txt', bytes: utf8.encode('Content1'));
    entry.createBinary(
        isProtected: false, name: 'test.txt', bytes: utf8.encode('Content2'));
    return await f.save();
  })();
  {
    final file = await TestUtil.readKdbxFileBytes(saved);
    final entry = file.body.rootGroup.entries
        .firstWhere((e) => e.label == 'addattachment');
    final binaries = entry.binaryEntries.toList();
    expect(entry.binaryEntries, hasLength(2));
    expect(binaries[0].key.key, 'test.txt');
    expect(binaries[0].value.value, IsUtf8String('Content1'));
    // must have been renamed.
    expect(binaries[1].key.key, 'test1.txt');
    expect(binaries[1].value.value, IsUtf8String('Content2'));
  }
}

void main() {
  Logger.root.level = Level.ALL;
  PrintAppender().attachToLogger(Logger.root);

  group('kdbx3 attachment', () {
    void expectKeepass2binariesContents(KdbxEntry entry) {
      final binaries = entry.binaryEntries;
      expect(binaries, hasLength(3));
      for (final binary in binaries) {
        switch (binary.key.key) {
          case 'example1.txt':
            expect(utf8.decode(binary.value.value), 'content1 example\n\n');
            break;
          case 'example2.txt':
            expect(utf8.decode(binary.value.value), 'content2 example\n\n');
            break;
          case 'keepasslogo.jpeg':
            expect(binary.value.value, hasLength(7092));
            break;
          default:
            fail('invalid key. ${binary.key}');
        }
      }
    }

    test('read binary', () async {
      final file = await TestUtil.readKdbxFile('test/keepass2binaries.kdbx');
      final entry = file.body.rootGroup.entries.first;
      expectKeepass2binariesContents(entry);
    });
    test('read write read', () async {
      final fileRead =
          await TestUtil.readKdbxFile('test/keepass2binaries.kdbx');
      final saved = await fileRead.save();
      final file = await TestUtil.readKdbxFileBytes(saved);
      final entry = file.body.rootGroup.entries.first;
      expectKeepass2binariesContents(entry);
    });
    test('modify file with binary in history', () async {
      final fileRead =
          await TestUtil.readKdbxFile('test/keepass2binaries.kdbx');
      void updateEntry(KdbxFile file) {
        final entry = fileRead.body.rootGroup.entries.first;
        entry.setString(KdbxKeyCommon.TITLE, PlainValue('example'));
      }

      updateEntry(fileRead);
      final saved = await fileRead.save();
      final file = await TestUtil.readKdbxFileBytes(saved);
      await file.save();
    });
    test('Add new attachment', () async {
      await _testAddNewAttachment('test/keepass2binaries.kdbx');
    });
    test('Remove attachment', () async {
      final saved = await (() async {
        final file = await TestUtil.readKdbxFile('test/keepass2binaries.kdbx');
        final entry = file.body.rootGroup.entries.first;
        expectKeepass2binariesContents(entry);
        expect(file.ctx.binariesIterable, hasLength(3));
        entry.removeBinary(KdbxKey('example1.txt'));
        expect(file.ctx.binariesIterable, hasLength(3));
        return await file.save();
      })();
      final file = await TestUtil.readKdbxFileBytes(saved);
      final entry = file.body.rootGroup.entries.first;
      expect(entry.binaryEntries, hasLength(2));
      expect(entry.binaryEntries.map((e) => (e.key.key)),
          ['example2.txt', 'keepasslogo.jpeg']);
      // the file itself will contain 3 items, because it is still
      // available in history.
      expect(file.ctx.binariesIterable, hasLength(3));
      expect(entry.history.last.binaryEntries, hasLength(3));
      // make sure the file can still be saved.
      await file.save();
    });
    test('keepassxc compatibility', () async {
      // keepass has files in arbitrary sort order.
      final file = await TestUtil.readKdbxFile(
          'test/test_files/binarytest-keepassxc.kdbx');
      final entry = file.body.rootGroup.entries.first;
      for (final name in ['a', 'b', 'c', 'd', 'e']) {
        expect(
          utf8.decode(entry.getBinary(KdbxKey('$name.txt'))!.value).trim(),
          name,
        );
      }
    });
  }, tags: ['kdbx3']);
  group('kdbx4 attachment', () {
    test('read binary', () async {
      final file =
          await TestUtil.readKdbxFile('test/keepass2kdbx4binaries.kdbx');

      expect(file.body.rootGroup.entries, hasLength(2));
      expectBinary(file.body.rootGroup.entries.first, 'example2.txt',
          IsUtf8String('content2 example\n\n'));
      expectBinary(file.body.rootGroup.entries.last, 'keepasslogo.jpeg',
          hasLength(7092));
    });
    test('read, write, read kdbx4', () async {
      final fileRead =
          await TestUtil.readKdbxFile('test/keepass2kdbx4binaries.kdbx');
      final saved = await fileRead.save();
      final file = await TestUtil.readKdbxFileBytes(saved);
      expect(file.body.rootGroup.entries, hasLength(2));
      expectBinary(file.body.rootGroup.entries.first, 'example2.txt',
          IsUtf8String('content2 example\n\n'));
      expectBinary(file.body.rootGroup.entries.last, 'keepasslogo.jpeg',
          hasLength(7092));
    });
    test('remove attachment kdbx4', () async {
      final saved = await (() async {
        final file =
            await TestUtil.readKdbxFile('test/keepass2kdbx4binaries.kdbx');
        final entry = file.body.rootGroup.entries.first;
        expectBinary(file.body.rootGroup.entries.first, 'example2.txt',
            IsUtf8String('content2 example\n\n'));
        expectBinary(file.body.rootGroup.entries.last, 'keepasslogo.jpeg',
            hasLength(7092));
        expect(file.ctx.binariesIterable, hasLength(2));
        entry.removeBinary(KdbxKey('example2.txt'));
        // the binary remains in the file, since it is referenced in the history
        expect(file.ctx.binariesIterable, hasLength(2));
        expect(file.dirtyObjects, [entry]);
        return await file.save();
      })();
      final file = await TestUtil.readKdbxFileBytes(saved);
      final entry = file.body.rootGroup.entries.first;
      expect(entry.binaryEntries, hasLength(0));
      expectBinary(file.body.rootGroup.entries.last, 'keepasslogo.jpeg',
          hasLength(7092));
      expect(file.ctx.binariesIterable, hasLength(2));
    });
    test('Add new attachment kdbx4', () async {
      await _testAddNewAttachment('test/keepass2kdbx4binaries.kdbx');
    });
    test('remove unused attachment kdbx4', () async {
      final saved = await (() async {
        final file =
            await TestUtil.readKdbxFile('test/keepass2kdbx4binaries.kdbx');
        final entry = file.body.rootGroup.entries.first;
        expectBinary(file.body.rootGroup.entries.first, 'example2.txt',
            IsUtf8String('content2 example\n\n'));
        expectBinary(file.body.rootGroup.entries.last, 'keepasslogo.jpeg',
            hasLength(7092));
        expect(file.ctx.binariesIterable, hasLength(2));
        entry.removeBinary(KdbxKey('example2.txt'));
        // the binary remains in the file, since it is referenced in the history
        expect(file.ctx.binariesIterable, hasLength(2));
        // but now we remove that reference...
        entry.history.clear();
        expect(file.dirtyObjects, [entry]);
        expect(entry.binaryEntries, hasLength(0));
        expectBinary(file.body.rootGroup.entries.last, 'keepasslogo.jpeg',
            hasLength(7092));
        // Context is not updated until file is saved (or cleaned up)
        expect(file.ctx.binariesIterable, hasLength(2));
        return await file.save();
      })();
      final file = await TestUtil.readKdbxFileBytes(saved);
      expect(file.ctx.binariesIterable, hasLength(1));
    });

    test('entry with attachment recycling retains binary in header', () async {
      final fileBase =
          await TestUtil.readKdbxFile('test/keepass2kdbx4binaries.kdbx');
      final entryToRecycle = fileBase.body.rootGroup.entries.first;
      fileBase.deleteEntry(entryToRecycle, false);
      final bin0 = fileBase.ctx.binariesIterable.first;
      final fileSaved = await TestUtil.saveAndRead(fileBase);
      expect(fileSaved.body.rootGroup.entries.length, 1);

      expectBinary(fileSaved.recycleBin!.entries.last, 'example2.txt',
          IsUtf8String('content2 example\n\n'));
      expect(fileSaved.ctx.binariesIterable.length, 2);
      expect(fileSaved.ctx.binariesIterable.first.value, bin0.value);
      expectBinary(fileSaved.body.rootGroup.entries.last, 'keepasslogo.jpeg',
          hasLength(7092));
    });

    test(
        'entry with attachment deleting removes binary from header after cleanup',
        () async {
      final fileBase =
          await TestUtil.readKdbxFile('test/keepass2kdbx4binaries.kdbx');
      final entryToDelete = fileBase.body.rootGroup.entries.first;
      fileBase.deleteEntry(entryToDelete, true);
      fileBase.body.cleanup();
      expect(fileBase.body.rootGroup.entries.length, 1);
      expect(fileBase.ctx.binariesIterable.length, 1);
      expectBinary(fileBase.body.rootGroup.entries.last, 'keepasslogo.jpeg',
          hasLength(7092));
      final bin0 = fileBase.ctx.binariesIterable.first;
      expect(bin0.value, hasLength(7092));
      await TestUtil.saveAndRead(fileBase);
    });

    test(
        'entry with attachment recycling and permanent deletion of another entry retains correct binary in header',
        () async {
      final fileBase =
          await TestUtil.readKdbxFile('test/keepass2kdbx4binaries.kdbx');
      final entryToRecycle = fileBase.body.rootGroup.entries.first;
      fileBase.deleteEntry(entryToRecycle, false);
      final bin0 = fileBase.ctx.binariesIterable.first;
      final fileIntermediate = await TestUtil.saveAndRead(fileBase);
      final entryToDelete = fileIntermediate.body.rootGroup.entries.first;
      fileBase.deleteEntry(entryToDelete, true);
      final fileSaved = await TestUtil.saveAndRead(fileIntermediate);
      expect(fileSaved.body.rootGroup.entries.length, 0);
      expectBinary(fileSaved.recycleBin!.entries.last, 'example2.txt',
          IsUtf8String('content2 example\n\n'));
      expect(fileSaved.ctx.binariesIterable.length, 1);
      expect(fileSaved.ctx.binariesIterable.first.value, bin0.value);
    });
  }, tags: ['kdbx4']);

  group('different attachments with the same hash', () {
    KdbxBinary binary(Uint8List bytes) =>
        KdbxBinary(isInline: false, isProtected: false, value: bytes);

    // Two different values with the same valueHashCode. They are searched for
    // rather than written down because the hash is built from int.hashCode,
    // which differs between platforms and SDK versions. The hash has 29 bits,
    // so a collision is expected within about 25,000 values.
    late final Uint8List first;
    late final Uint8List second;
    setUpAll(() {
      final seen = <int, Uint8List>{};
      for (var i = 0; i < 1 << 24; i++) {
        final bytes = Uint8List(4)..buffer.asByteData().setUint32(0, i);
        final earlier =
            seen.putIfAbsent(binary(bytes).valueHashCode, () => bytes);
        if (!identical(earlier, bytes)) {
          first = earlier;
          second = bytes;
          return;
        }
      }
      fail('No two values with the same hash were found');
    });

    KdbxEntry addEntry(KdbxFile file, String label, Uint8List bytes) {
      final entry = KdbxEntry.create(file, file.body.rootGroup)..label = label;
      file.body.rootGroup.addEntry(entry);
      entry.createBinary(isProtected: false, name: '$label.txt', bytes: bytes);
      return entry;
    }

    KdbxEntry entryLabelled(KdbxFile file, String label) =>
        file.body.rootGroup.entries.values.firstWhere((e) => e.label == label);

    test('collide, so the tests below test what they are meant to', () {
      expect(first, isNot(second));
      expect(binary(first).valueHashCode, binary(second).valueHashCode);
    });

    test('are not equal', () {
      expect(binary(first).valueEqual(binary(second)), isFalse);
      expect(binary(second).valueEqual(binary(first)), isFalse);
      expect(
          binary(first).valueEqual(binary(Uint8List.fromList(first))), isTrue);
    });

    test('each keep their own content through a merge', () async {
      final file = TestUtil.createEmptyFileV3();
      addEntry(file, 'first', first);
      final other = await TestUtil.saveAndRead(file);
      addEntry(other, 'second', second);
      file.merge(other);
      expectBinary(entryLabelled(file, 'first'), 'first.txt', first);
      expectBinary(entryLabelled(file, 'second'), 'second.txt', second);
      final saved = await TestUtil.saveAndRead(file);
      expectBinary(entryLabelled(saved, 'first'), 'first.txt', first);
      expectBinary(entryLabelled(saved, 'second'), 'second.txt', second);
    });

    test('each keep their own content through an import', () async {
      final file = TestUtil.createEmptyFileV3();
      addEntry(file, 'first', first);
      final other = TestUtil.createEmptyFileV3();
      addEntry(other, 'second', second);
      final imported = file.import(other);
      expectBinary(imported.entries.values.single, 'second.txt', second);
      final saved = await TestUtil.saveAndRead(file);
      expectBinary(entryLabelled(saved, 'first'), 'first.txt', first);
    });
  });
}

class IsUtf8String extends CustomMatcher {
  IsUtf8String(dynamic matcher) : super('is utf8 string', 'utf8', matcher);

  @override
  Object? featureValueOf(dynamic actual) {
    if (actual is Uint8List) {
      return utf8.decode(actual);
    }
    return super.featureValueOf(actual);
  }
}
