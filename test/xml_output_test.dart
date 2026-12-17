import 'dart:io';
import 'dart:typed_data';

import 'package:kdbx/kdbx.dart';
import 'package:kdbx/src/crypto/protected_salt_generator.dart';
import 'package:kdbx/src/utils/xml_writer.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

import 'internal/test_utils.dart';

/// The exact XML that saving writes must not change by accident (for example when the way it is built is made
/// faster): the XML of each fixture, with a fixed key for the protected values, is compared with a golden copy in
/// test/xml_golden/. To update them after an intended change: `UPDATE_GOLDENS=1 dart test test/xml_output_test.dart`.
///
/// test/test_files/xml_golden_source.kdbx (password asdf) has what the other fixtures lack: groups nested several levels
/// deep, entry history, protected and plain extra fields, custom data and an attachment. It was made by
/// `MAKE_GOLDEN_SOURCE=1 dart test test/xml_output_test.dart` ([makeGoldenSource]). Its history items have UUIDs of
/// their own, not their entry's, as files written by older versions after an import do; the golden XML has them
/// written with their entry's UUID, as saving now corrects them.
void main() {
  TestUtil.setupLogging();
  final update = Platform.environment['UPDATE_GOLDENS'] == '1';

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

  /// Always the same key, so the protected values encrypt to the same text every time
  ProtectedSaltGenerator fixedSalt() => ProtectedSaltGenerator.chacha20(Uint8List.fromList(List.generate(64, (i) => i)));

  for (final MapEntry(key: path, value: password) in fixtures.entries) {
    test('the XML written for $path is unchanged', () async {
      final file = await TestUtil.readKdbxFile(path, password: password);
      final document = file.body.generateXml(fixedSalt());
      // What saving writes, which must be what package:xml would write
      final xml = writeXml(document);
      expect(xml, document.toXmlString());
      final golden = File('test/xml_golden/${path.split('/').last.replaceAll('.kdbx', '.xml')}');
      if (update) {
        golden
          ..createSync(recursive: true)
          ..writeAsStringSync(xml);
        return;
      }
      expect(xml, golden.readAsStringSync());
    });
  }

  test('the fast writer writes awkward text and other nodes exactly as package:xml does', () {
    final awkward = [
      '',
      'plain',
      'a & b < c > d',
      'quote " apostrophe \' end',
      'cdata end ]]> and ] alone',
      'tab\tline\nreturn\r',
      String.fromCharCodes([for (var c = 1; c < 0x20; c++) c]),
      String.fromCharCodes([for (var c = 0x7F; c < 0xA1; c++) c]),
      'emoji 😀 and accents é',
    ];
    for (final value in awkward) {
      final element = XmlElement(XmlName('E'), [
        XmlAttribute(XmlName('double'), value),
        XmlAttribute(XmlName('single'), value, XmlAttributeType.SINGLE_QUOTE),
      ], [
        XmlText(value),
        XmlCDATA('cdata $value'),
        XmlComment(' comment '),
        XmlElement(XmlName('Empty')),
        XmlElement(XmlName('Open'), const [], const [], false),
        XmlElement(XmlName('Prefixed', 'p')),
      ]);
      final document = XmlDocument([XmlProcessing('xml', 'version="1.0"'), element]);
      expect(writeXml(document), document.toXmlString(), reason: value);
    }
  });

  test('makes the golden source vault', makeGoldenSource, skip: Platform.environment['MAKE_GOLDEN_SOURCE'] != '1');

  test('generating the XML twice gives the same result', () async {
    final file = await TestUtil.readKdbxFile('test/test_files/xml_golden_source.kdbx');
    final first = file.body.generateXml(fixedSalt()).toXmlString();
    expect(file.body.generateXml(fixedSalt()).toXmlString(), first);
  });
}

/// Makes test/test_files/xml_golden_source.kdbx
Future<void> makeGoldenSource() async {
  final format = TestUtil.kdbxFormat();
  final file = format.create(Credentials(ProtectedValue.fromString('asdf')), 'Golden source');
  var parent = file.body.rootGroup;
  for (var depth = 0; depth < 4; depth++) {
    final group = file.createGroup(parent: parent, name: 'Level $depth');
    for (var i = 0; i < 3; i++) {
      final entry = KdbxEntry.create(file, group);
      group.addEntry(entry);
      entry
        ..setString(KdbxKeyCommon.TITLE, PlainValue('Entry $depth.$i & <co>'))
        ..setString(KdbxKeyCommon.USER_NAME, PlainValue('user$i@example.com'))
        ..setString(KdbxKeyCommon.PASSWORD, ProtectedValue.fromString('secret "$depth$i" \'x\''))
        ..setString(KdbxKey('Plain field'), PlainValue('line one\nline two\ttab'))
        ..setString(KdbxKey('Protected field'), ProtectedValue.fromString('hidden $i'))
        ..setCustomData('custom key', 'custom value $i')
        ..tags.set(['tag$i', 'shared']);
      if (i == 0) {
        entry.createBinary(isProtected: false, name: 'a.bin', bytes: Uint8List.fromList(List.generate(300, (b) => b % 256)));
      }
      for (var h = 0; h < 2; h++) {
        // A random UUID, not the entry's (see the comment on main)
        final old = KdbxEntry.create(file, group, isHistoryEntry: true)
          ..setString(KdbxKeyCommon.TITLE, PlainValue('Old $depth.$i.$h'))
          ..setString(KdbxKeyCommon.PASSWORD, ProtectedValue.fromString('old secret $h'));
        entry.history.add(old);
      }
    }
    parent = group;
  }
  await File('test/test_files/xml_golden_source.kdbx').writeAsBytes(await format.save(file));
}
