import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:kdbx/kdbx.dart';
import 'package:kdbx/src/crypto/protected_salt_generator.dart';
import 'package:kdbx/src/utils/xml_parser.dart';
import 'package:kdbx/src/utils/xml_writer.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

import 'internal/test_utils.dart';

/// Reading and saving in slices of work (with a [KdbxProgress]) must give exactly what doing it in one piece gives, keep
/// the vault consistent when it changes between slices, and report its progress sensibly.
void main() {
  TestUtil.setupLogging();

  const fixtures = <String, String>{
    'test/aeskdf.kdbx': 'asdf',
    'test/chacha20.kdbx': 'asdf',
    'test/FooBar.kdbx': 'FooBar',
    'test/kdbx4_keeweb.kdbx': 'asdf',
    'test/keepass2binaries.kdbx': 'asdf',
    'test/keepass2kdbx4binaries.kdbx': 'asdf',
    'test/keepass2test.kdbx': 'asdf',
    'test/keepassxcpasswords.kdbx': 'asdf',
    'test/test_files/tombstonetest.kdbx': 'asdf',
    'test/test_files/xml_golden_source.kdbx': 'asdf',
  };

  ProtectedSaltGenerator fixedSalt() => ProtectedSaltGenerator.chacha20(Uint8List.fromList(List.generate(64, (i) => i)));

  /// Pauses after every piece of work, the most demanding case
  KdbxProgress everyStep({List<double>? fractions, void Function()? onPause, void Function()? onDone}) {
    return KdbxProgress(
      slice: Duration.zero,
      onProgress: fractions?.add,
      onDone: onDone,
      yieldToEventLoop: () async {
        onPause?.call();
        await Future<void>.delayed(Duration.zero);
      },
    );
  }

  String xmlOf(KdbxFile file) => writeXml(file.body.generateXml(fixedSalt()));

  group('saving in slices', () {
    for (final MapEntry(key: path, value: password) in fixtures.entries) {
      test('builds and writes the same XML for $path', () async {
        final file = await TestUtil.readKdbxFile(path, password: password);
        final expected = utf8.encode(xmlOf(file));
        final progress = everyStep();
        final document = await file.body.generateXmlAsync(fixedSalt(), progress.stage(0, 0.5), progress.stage(0.5, 0.7));
        final actual = await writeXmlBytes(document, progress.stage(0.7, 1));
        expect(actual, expected);
      });
    }

    test('reports progress that only increases, from 0 to 1, and finishes once', () async {
      final file = await TestUtil.readKdbxFile('test/test_files/xml_golden_source.kdbx');
      final fractions = <double>[];
      var pauses = 0;
      var done = 0;
      await file.kdbxFormat.save(
        file,
        progress: everyStep(fractions: fractions, onPause: () => pauses++, onDone: () => done++),
      );
      expect(pauses, greaterThan(10));
      expect(done, 1);
      expect(fractions.first, 0);
      expect(fractions.last, 1);
      for (var i = 1; i < fractions.length; i++) {
        expect(fractions[i], greaterThan(fractions[i - 1]));
      }
    });

    test('a failed save finishes its progress without reaching 1', () async {
      final file = await TestUtil.readKdbxFile('test/test_files/xml_golden_source.kdbx');
      file.kdbxFormat.bodyTransformer = const _FailingTransformer();
      final fractions = <double>[];
      var done = 0;
      await expectLater(
        file.kdbxFormat.save(file, progress: everyStep(fractions: fractions, onDone: () => done++)),
        throwsA(isA<StateError>()),
      );
      expect(done, 1);
      expect(fractions.last, lessThan(1));
    });

    test('saves a consistent vault when entries change while it pauses', () async {
      final file = TestUtil.createEmptyFile();
      final root = file.body.rootGroup;
      KdbxEntry add(String title) {
        final entry = KdbxEntry.create(file, root);
        root.addEntry(entry);
        entry.setString(KdbxKeyCommon.TITLE, PlainValue(title));
        return entry;
      }

      final first = add('First');
      add('Second');
      final third = add('Third');
      file.onSaved();

      var changed = false;
      final bytes = await file.kdbxFormat.save(
        file,
        progress: everyStep(
          onPause: () {
            // At the first pause, after the first entry's XML was built
            if (changed) {
              return;
            }
            changed = true;
            first.setString(KdbxKeyCommon.TITLE, PlainValue('First, changed'));
            file.deleteEntry(third, true);
            add('Added');
          },
        ),
      );
      expect(changed, isTrue);

      final saved = await TestUtil.readKdbxFileBytes(bytes);
      final titles = saved.body.rootGroup.entries.values.map((e) => e.getString(KdbxKeyCommon.TITLE)?.getText());
      // The first as it was when it was built, the third gone (it was removed before the groups were written) and the
      // added one there
      expect(titles, ['First', 'Second', 'Added']);
      // The change to the first is not in what was saved, so it is still to be saved
      expect(file.dirtyObjects, contains(first));
      final again = await TestUtil.readKdbxFileBytes(await file.save());
      expect(
        again.body.rootGroup.entries.values.map((e) => e.getString(KdbxKeyCommon.TITLE)?.getText()),
        ['First, changed', 'Second', 'Added'],
      );
    });
  });

  group('reading in slices', () {
    // (aeskdf.kdbx takes many seconds to derive its key, and these read each file twice)
    for (final MapEntry(key: path, value: password) in fixtures.entries.where((e) => e.key != 'test/aeskdf.kdbx')) {
      test('reads the same vault from $path', () async {
        final bytes = await File(path).readAsBytes();
        final credentials = Credentials(ProtectedValue.fromString(password));
        final whole = await TestUtil.kdbxFormat().read(bytes, credentials);
        final fractions = <double>[];
        var pauses = 0;
        final sliced = await TestUtil.kdbxFormat()
            .read(bytes, credentials, progress: everyStep(fractions: fractions, onPause: () => pauses++));
        expect(xmlOf(sliced), xmlOf(whole));
        expect(pauses, greaterThan(0));
        expect(fractions.last, 1);
      });
    }

    test('the parser gives the same tree in slices', () async {
      xmlParserFallbacks = 0;
      final files = Directory('test/xml_golden').listSync().whereType<File>().where((f) => f.path.endsWith('.xml'));
      for (final file in files) {
        final input = file.readAsStringSync();
        final sliced = await parseXmlDocumentInSlices(input, everyStep().stage(0, 1));
        expect(sliced.toXmlString(), parseXmlDocument(input).toXmlString(), reason: file.path);
      }
      expect(xmlParserFallbacks, 0);
      // and leaves what it does not handle to package:xml, as parseXmlDocument does
      const unusual = '<!DOCTYPE a><a><b/></a>';
      expect((await parseXmlDocumentInSlices(unusual, everyStep().stage(0, 1))).toXmlString(),
          XmlDocument.parse(unusual).toXmlString());
      await expectLater(parseXmlDocumentInSlices('<a><b></a>', everyStep().stage(0, 1)), throwsA(isA<XmlException>()));
    });

    test('UTF-8 is decoded the same in pieces, characters split between them included', () async {
      // Long enough for several pieces, with characters of 1 to 4 bytes landing on every boundary
      final text = List.generate(700000, (i) => const ['a', 'é', '€', '😀'][i % 4]).join();
      final bytes = utf8.encode(text);
      expect(await KdbxFormat.decodeUtf8InSlices(bytes, everyStep().stage(0, 1)), text);
      await expectLater(
        KdbxFormat.decodeUtf8InSlices(Uint8List.fromList(List.filled(3 << 20, 0x80)), everyStep().stage(0, 1)),
        throwsFormatException,
      );
    });
  });

  group('merging and importing in slices', () {
    /// Every entry of [file]: its group path, fields, tags and history, without UUIDs (an import makes new ones)
    List<String> contents(KdbxFile file) {
      final out = <String>[];
      void visit(KdbxGroup group, String path) {
        final here = '$path/${group.name.get()}';
        out.add('group $here');
        for (final child in group.groups.values) {
          visit(child, here);
        }
        for (final entry in group.entries.values) {
          final fields = entry.stringEntries.map((e) => '${e.key.key}=${e.value?.getText()}').join(',');
          out.add('entry $here: $fields tags=${entry.tags.get()} history=${entry.history.length} '
              'binaries=${entry.binaryEntries.length}');
        }
      }

      visit(file.body.rootGroup, '');
      return out;
    }

    test('merging gives the same vault in slices as in one piece', () async {
      var now = DateTime.utc(2026, 1, 1);
      final clock = Clock(() => now);
      void later() => now = now.add(const Duration(minutes: 1));

      await withClock(clock, () async {
        final original = await TestUtil.readKdbxFile('test/test_files/xml_golden_source.kdbx');
        final originalBytes = await original.save();
        final local = await TestUtil.readKdbxFileBytes(originalBytes);
        final remote = await TestUtil.readKdbxFileBytes(originalBytes);
        List<KdbxGroup> groupsOf(KdbxFile f) => f.body.rootGroup.getAllGroups().values.toList();
        List<KdbxEntry> entriesOf(KdbxFile f) => f.body.rootGroup.getAllEntries().values.toList();

        // Changes on both sides, the remote ones later: edits, an entry edited on both, new entries and groups, moves
        // and a permanent deletion
        later();
        entriesOf(local)[0].setString(KdbxKeyCommon.TITLE, PlainValue('Local edit'));
        entriesOf(local)[1].setString(KdbxKeyCommon.USER_NAME, PlainValue('local user'));
        final localNew = KdbxEntry.create(local, groupsOf(local)[1]);
        groupsOf(local)[1].addEntry(localNew);
        localNew.setString(KdbxKeyCommon.TITLE, PlainValue('Added locally'));
        later();
        entriesOf(remote)[1].setString(KdbxKeyCommon.USER_NAME, PlainValue('remote user'));
        entriesOf(remote)[2].setString(KdbxKeyCommon.PASSWORD, ProtectedValue.fromString('remote secret'));
        final remoteGroup = remote.createGroup(parent: remote.body.rootGroup, name: 'Remote group');
        for (var i = 0; i < 5; i++) {
          final entry = KdbxEntry.create(remote, remoteGroup);
          remoteGroup.addEntry(entry);
          entry.setString(KdbxKeyCommon.TITLE, PlainValue('Remote $i'));
        }
        remote.move(entriesOf(remote)[4], groupsOf(remote)[2]);
        remote.move(groupsOf(remote)[0], remoteGroup);
        remote.deleteEntry(entriesOf(remote)[6], true);
        later();

        final localBytes = await local.save();
        final remoteBytes = await remote.save();
        final whole = await TestUtil.readKdbxFileBytes(localBytes);
        final sliced = await TestUtil.readKdbxFileBytes(localBytes);
        final wholeContext = whole.merge(await TestUtil.readKdbxFileBytes(remoteBytes));
        final fractions = <double>[];
        var pauses = 0;
        final slicedContext = await sliced.mergeInSlices(await TestUtil.readKdbxFileBytes(remoteBytes),
            progress: everyStep(fractions: fractions, onPause: () => pauses++));

        expect(xmlOf(sliced), xmlOf(whole));
        expect(slicedContext.changes.length, wholeContext.changes.length);
        expect(slicedContext.changes.length, greaterThan(5), reason: 'the merge did something');
        expect(contents(sliced), contains(contains('Remote 4')));
        expect(pauses, greaterThan(5));
        expect(fractions.last, 1);
      });
    });

    test('importing gives the same entries in slices as in one piece', () async {
      final source = await TestUtil.readKdbxFile('test/test_files/xml_golden_source.kdbx');
      final whole = TestUtil.createEmptyFile();
      final sliced = TestUtil.createEmptyFile();
      whole.import(source, groupName: 'Imported');
      final fractions = <double>[];
      final group = await sliced.importInSlices(source,
          groupName: 'Imported', progress: everyStep(fractions: fractions));

      expect(group.name.get(), 'Imported');
      expect(contents(sliced), contents(whole));
      expect(contents(sliced).where((line) => line.startsWith('entry')), hasLength(12));
      expect(fractions.last, 1);
      // and what was imported saves and reads back
      final read = await TestUtil.readKdbxFileBytes(await sliced.save());
      expect(contents(read), contents(sliced));
    });
  });

  group('body transformer', () {
    test('saving and reading use the format\'s transformer', () async {
      final format = TestUtil.kdbxFormat();
      final counting = _CountingTransformer();
      format.bodyTransformer = counting;
      final file = format.create(Credentials(ProtectedValue.fromString('asdf')), 'Transformed');
      final bytes = await format.save(file);
      expect(counting.encoded, 1);
      final read = await format.read(bytes, Credentials(ProtectedValue.fromString('asdf')));
      expect(counting.decoded, 1);
      expect(read.body.meta.databaseName.get(), 'Transformed');
      // and what it writes is a normal file
      expect((await TestUtil.readKdbxFileBytes(bytes)).body.meta.databaseName.get(), 'Transformed');
    });

    for (final cipher in Cipher.values) {
      test('the Dart transformer round trips with $cipher, and rejects a changed block', () async {
        final params = KdbxBodyParams(
          cipher: cipher,
          cipherKey: Uint8List.fromList(List.generate(32, (i) => i)),
          iv: Uint8List.fromList(List.generate(cipher == Cipher.aes ? 16 : 12, (i) => 100 + i)),
          hmacKey: Uint8List.fromList(List.generate(64, (i) => 200 - i)),
          compressed: true,
        );
        // More than one HMAC block
        final content = Uint8List.fromList(List.generate(2500000, (i) => (i * 7919) % 251));
        const transformer = DartKdbxBodyTransformer();
        final encoded = await transformer.encode(content, params);
        expect(await transformer.decode(encoded, params), content);
        expect(DartKdbxBodyTransformer.decodeSync(DartKdbxBodyTransformer.encodeSync(content, params), params), content);
        final tampered = Uint8List.fromList(encoded)..[100] ^= 1;
        await expectLater(transformer.decode(tampered, params), throwsA(isA<KdbxCorruptedFileException>()));
      });
    }
  });
}

class _CountingTransformer extends KdbxBodyTransformer {
  int encoded = 0;
  int decoded = 0;

  @override
  Future<Uint8List> encode(Uint8List content, KdbxBodyParams params) {
    encoded++;
    return const DartKdbxBodyTransformer().encode(content, params);
  }

  @override
  Future<Uint8List> decode(Uint8List blocks, KdbxBodyParams params) {
    decoded++;
    return const DartKdbxBodyTransformer().decode(blocks, params);
  }
}

class _FailingTransformer extends KdbxBodyTransformer {
  const _FailingTransformer();

  @override
  Future<Uint8List> encode(Uint8List content, KdbxBodyParams params) async => throw StateError('no');

  @override
  Future<Uint8List> decode(Uint8List blocks, KdbxBodyParams params) async => throw StateError('no');
}
