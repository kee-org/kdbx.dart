import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:kdbx/kdbx.dart';
import 'package:test/test.dart';

/// A custom icon that is no longer used is removed when the file is saved, and
/// its deletion is recorded. Another copy of the file may still be using it, or
/// start to, so a merge must bring the icon back along with whatever uses it.
void main() {
  for (final sliced in [false, true]) {
    group(sliced ? 'mergeInSlices' : 'merge', () {
      final format = KdbxFormat();
      final credentials = Credentials(ProtectedValue.fromString('test'));
      late DateTime now;
      late Uint8List original;
      late KdbxUuid iconUuid;

      Future<T> timed<T>(Future<T> Function() body) =>
          withClock(Clock(() => now), body);
      void later() => now = now.add(const Duration(minutes: 1));

      Future<KdbxFile> open(Uint8List bytes) => format.read(bytes, credentials);
      Future<KdbxFile> reopen(KdbxFile file) async => open(await file.save());
      Future<void> merge(KdbxFile into, KdbxFile from) async =>
          sliced ? await into.mergeInSlices(from) : into.merge(from);

      KdbxEntry entry(KdbxFile file, String title) => file.body.rootGroup
          .getAllEntries()
          .values
          .singleWhere((e) => e.label == title);
      KdbxGroup folder(KdbxFile file) => file.body.rootGroup.groups.values
          .singleWhere((g) => g.name.get() == 'folder');

      /// Deletes the only entry using the icon, so that saving removes it
      Future<KdbxFile> withIconDeleted() async {
        later();
        final file = await open(original);
        file.deleteEntry(entry(file, 'owner'), true);
        final saved = await reopen(file);
        expect(saved.body.meta.customIcons, isEmpty);
        return saved;
      }

      setUp(() async {
        now = DateTime.utc(2026);
        await timed(() async {
          final file = format.create(credentials, 'test');
          final root = file.body.rootGroup;
          file.createGroup(parent: root, name: 'folder');
          for (final title in ['plain', 'owner']) {
            final e = KdbxEntry.create(file, root);
            root.addEntry(e);
            e.setString(KdbxKeyCommon.TITLE, PlainValue(title));
          }
          final icon = KdbxCustomIcon(
              uuid: KdbxUuid.random(), data: Uint8List.fromList([1, 2, 3]));
          iconUuid = icon.uuid;
          entry(file, 'owner').customIcon = icon;
          original = await file.save();
        });
      });

      test(
          'icon given to an entry elsewhere after it was deleted here',
          () => timed(() async {
                final local = await withIconDeleted();
                later();
                final remote = await open(original);
                entry(remote, 'plain').customIcon =
                    remote.body.meta.customIcons[iconUuid];

                await merge(local, await reopen(remote));

                expect(entry(local, 'plain').customIconUuid.get(), iconUuid);
                expect(entry(local, 'plain').customIcon?.data, [1, 2, 3]);
                final saved = await reopen(local);
                expect(entry(saved, 'plain').customIcon?.data, [1, 2, 3]);
              }));

      test(
          'icon given to a group elsewhere after it was deleted here',
          () => timed(() async {
                final local = await withIconDeleted();
                later();
                final remote = await open(original);
                folder(remote).customIcon =
                    remote.body.meta.customIcons[iconUuid];

                await merge(local, await reopen(remote));

                expect(folder(local).customIcon?.data, [1, 2, 3]);
              }));

      test(
          'icon used only by incoming history',
          () => timed(() async {
                final local = await withIconDeleted();
                later();
                var remote = await open(original);
                entry(remote, 'plain').customIcon =
                    remote.body.meta.customIcons[iconUuid];
                remote = await reopen(remote);
                later();
                entry(remote, 'plain').customIcon = null;

                await merge(local, await reopen(remote));

                final history = entry(local, 'plain')
                    .history
                    .where((e) => e.customIconUuid.get() == iconUuid);
                expect(history, isNotEmpty);
                expect(local.body.meta.customIcons.keys, contains(iconUuid));
              }));

      test(
          'icon already missing here is recovered from a copy that has it',
          () => timed(() async {
                final local = await withIconDeleted();
                later();
                entry(local, 'plain').customIconUuid.set(iconUuid);
                final broken = await reopen(local);
                expect(entry(broken, 'plain').customIconUuid.get(), iconUuid);
                expect(entry(broken, 'plain').customIcon, isNull);

                await merge(broken, await open(original));

                expect(entry(broken, 'plain').customIcon?.data, [1, 2, 3]);
              }));

      test(
          'deleted icon that nothing uses stays deleted',
          () => timed(() async {
                final local = await withIconDeleted();

                await merge(local, await open(original));

                expect(local.body.meta.customIcons, isEmpty);
              }));
    });
  }
}
