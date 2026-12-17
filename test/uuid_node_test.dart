import 'dart:typed_data';

import 'package:kdbx/kdbx.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

void main() {
  group('a UUID element with no value', () {
    final format = KdbxFormat();
    final credentials = Credentials(ProtectedValue.fromString('test'));

    KdbxEntry createEntry() {
      final file = format.create(credentials, 'test');
      final entry = KdbxEntry.create(file, file.body.rootGroup);
      file.body.rootGroup.addEntry(entry);
      return entry;
    }

    void addEmpty(KdbxNode node, String name) =>
        node.node.children.add(XmlElement(XmlName(name)));

    test('is read as null', () {
      final entry = createEntry();
      addEmpty(entry, 'CustomIconUUID');
      expect(entry.customIconUuid.get(), isNull);
      expect(entry.customIcon, isNull);
    });

    test('is what clearing a custom icon leaves, including after reopening',
        () async {
      final entry = createEntry();
      entry.customIcon = KdbxCustomIcon(
          uuid: KdbxUuid.random(), data: Uint8List.fromList([1, 2, 3]));
      entry.customIcon = null;
      expect(entry.customIconUuid.get(), isNull);

      final file = entry.file!;
      final reopened = await format.read(await file.save(), credentials);
      final read = reopened.body.rootGroup.getAllEntries().values.single;
      expect(read.customIconUuid.get(), isNull);
    });

    test('can be given a value again', () {
      final entry = createEntry();
      addEmpty(entry, 'CustomIconUUID');
      final uuid = KdbxUuid.random();
      entry.customIconUuid.set(uuid);
      expect(entry.customIconUuid.get(), uuid);
      expect(entry.node.findElements('CustomIconUUID'), hasLength(1));
    });

    test('means there is no recycle bin', () {
      final file = format.create(credentials, 'test');
      file.body.meta.node.children
        ..removeWhere(
            (e) => e is XmlElement && e.name.local == 'RecycleBinUUID')
        ..add(XmlElement(XmlName('RecycleBinUUID')));
      expect(file.body.meta.recycleBinUUID.get(), isNull);
      expect(file.recycleBin, isNull);
    });

    test('is still returned as the UUID of an object', () {
      final entry = createEntry();
      entry.node.findElements('UUID').single.children.clear();
      expect(entry.uuid, const KdbxUuid(''));
    });
  });
}
