@Tags(['kdbx4'])
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:kdbx/kdbx.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'internal/test_utils.dart';

final _logger = Logger('kdbx_argon2id_test');

String _hex(Uint8List bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

VarDictionary _argon2Parameters(KdfType type) {
  return VarDictionary([
    KdfField.uuid.item(KeyEncrypterKdf.kdfUuidForType(type).toBytes()),
    KdfField.salt.item(Uint8List.fromList(utf8.encode('somesaltsomesalt'))),
    KdfField.parallelism.item(1),
    KdfField.iterations.item(2),
    // Bytes, encryptArgon2 divides by 1024 to get KiB.
    KdfField.memory.item(1024 * 1024),
    KdfField.version.item(0x13),
  ]);
}

void main() {
  TestUtil.setupLogging();

  group('Argon2id KDBX files', () {
    test('create, save and read back with the correct password', () async {
      final file = TestUtil.createEmptyFileWithCredentialsV4Argon2Id(
          Credentials(ProtectedValue.fromString('asdf')));
      TestUtil.createEntry(file, file.body.rootGroup, 'user', 'pass');

      final bytes = await file.save();
      final read = await TestUtil.readKdbxFileBytes(bytes, password: 'asdf');
      final entries = read.body.rootGroup.getAllEntries().values.toList();
      expect(entries, hasLength(1));
      expect(
          entries.first.getString(KdbxKeyCommon.USER_NAME)!.getText(), 'user');
      expect(
          entries.first.getString(KdbxKeyCommon.PASSWORD)!.getText(), 'pass');
    });

    test('reading with a wrong password throws KdbxInvalidKeyException',
        () async {
      final file = TestUtil.createEmptyFileWithCredentialsV4Argon2Id(
          Credentials(ProtectedValue.fromString('asdf')));
      final bytes = await file.save();

      await expectLater(
        TestUtil.readKdbxFileBytes(bytes, password: 'wrong'),
        throwsA(isA<KdbxInvalidKeyException>()),
      );
    });

    test('saving keeps the Argon2id KDF type across save and re-read',
        () async {
      final file = TestUtil.createEmptyFileWithCredentialsV4Argon2Id(
          Credentials(ProtectedValue.fromString('asdf')));
      expect(KeyEncrypterKdf.kdfTypeFor(file.header.readKdfParameters),
          KdfType.Argon2id);

      final read = await TestUtil.saveAndRead(file);
      expect(KeyEncrypterKdf.kdfTypeFor(read.header.readKdfParameters),
          KdfType.Argon2id);

      final readAgain = await TestUtil.saveAndRead(read);
      expect(KeyEncrypterKdf.kdfTypeFor(readAgain.header.readKdfParameters),
          KdfType.Argon2id);
    });

    test('changing the password regenerates the KDF salt and keeps Argon2id',
        () async {
      final file = TestUtil.createEmptyFileWithCredentialsV4Argon2Id(
          Credentials(ProtectedValue.fromString('asdf')));
      TestUtil.createEntry(file, file.body.rootGroup, 'user', 'pass');
      final saltBefore = KdfField.salt.read(file.header.readKdfParameters)!;

      file.changePassword('newpassword');

      final saltAfter = KdfField.salt.read(file.header.readKdfParameters)!;
      expect(_hex(saltAfter), isNot(_hex(saltBefore)));
      expect(KeyEncrypterKdf.kdfTypeFor(file.header.readKdfParameters),
          KdfType.Argon2id);

      final bytes = await file.save();
      await expectLater(
        TestUtil.readKdbxFileBytes(bytes, password: 'asdf'),
        throwsA(isA<KdbxInvalidKeyException>()),
      );
      final read =
          await TestUtil.readKdbxFileBytes(bytes, password: 'newpassword');
      expect(read.body.rootGroup.getAllEntries(), hasLength(1));
      expect(KeyEncrypterKdf.kdfTypeFor(read.header.readKdfParameters),
          KdfType.Argon2id);
    });
  });

  group('Known-answer KDF', () {
    // Expected values computed independently with argon2-cffi 25.1.0:
    //   hash_secret_raw(b'password', b'somesaltsomesalt', time_cost=2,
    //                   memory_cost=1024, parallelism=1, hash_len=32,
    //                   type=Type.ID, version=0x13)
    // and the same with type=Type.D for Argon2d.
    const expectedArgon2id =
        '08a19ee7f6d7f589c2ab6af18d6e724172b19f7d6fd462b38430ab31ceabeaf0';
    const expectedArgon2d =
        'da8b0f07d4e9cf5adf1e5f0f9b1f2520ebb61c23722d924882f690cc9917c163';

    test('Argon2id matches the reference hash', () async {
      final kdbxFormat = TestUtil.kdbxFormat();
      final kdf = KeyEncrypterKdf(kdbxFormat.argon2, kdbxFormat.cache);
      final key = Uint8List.fromList(utf8.encode('password'));

      final result =
          await kdf.encrypt(key, _argon2Parameters(KdfType.Argon2id));
      _logger.fine('argon2id result length ${result.length}');
      expect(_hex(result), expectedArgon2id);
    });

    test('Argon2d matches the reference hash', () async {
      final kdbxFormat = TestUtil.kdbxFormat();
      final kdf = KeyEncrypterKdf(kdbxFormat.argon2, kdbxFormat.cache);
      final key = Uint8List.fromList(utf8.encode('password'));

      final result = await kdf.encrypt(key, _argon2Parameters(KdfType.Argon2d));
      expect(_hex(result), expectedArgon2d);
    });
  });
}
