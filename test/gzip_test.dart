import 'dart:math';
import 'dart:typed_data';

import 'package:kdbx/src/utils/gzip.dart';
import 'package:kdbx/src/utils/gzip_archive.dart' as archive_impl;
import 'package:test/test.dart';

// Runs on the VM and in the browser (`dart test -p chrome`, optionally `--compiler dart2wasm`). On the VM the default
// implementation is the native one, and in the browser the asynchronous one is the browser's CompressionStream, so this
// also proves that every implementation reads what the others write.
void main() {
  final random = Random(42);
  final samples = <String, Uint8List>{
    'empty': Uint8List(0),
    'one byte': Uint8List.fromList([7]),
    'text': Uint8List.fromList(('<KeePassFile>' * 500).codeUnits),
    'random': Uint8List.fromList(List.generate(100000, (_) => random.nextInt(256))),
    'large text': Uint8List.fromList(List.generate(3 << 20, (i) => 0x41 + (i * 7919 % 26) ~/ 3)),
  };

  group('default implementation', () {
    samples.forEach((name, bytes) {
      test('round trip: $name', () {
        expect(gzipDecode(gzipEncode(bytes)), bytes);
      });
    });
  });

  group('asynchronous implementation', () {
    samples.forEach((name, bytes) {
      test('round trip: $name', () async {
        expect(await gzipDecodeAsync(await gzipEncodeAsync(bytes)), bytes);
      });
      test('reads what the other implementations write: $name', () async {
        expect(await gzipDecodeAsync(gzipEncode(bytes)), bytes);
        expect(await gzipDecodeAsync(archive_impl.gzipEncode(bytes)), bytes);
      });
      test('the other implementations read what it writes: $name', () async {
        final compressed = await gzipEncodeAsync(bytes);
        expect(gzipDecode(compressed), bytes);
        expect(archive_impl.gzipDecode(compressed), bytes);
      });
    });

    // The browser's DecompressionStream rejects it, so the web implementation must fall back to package:archive (which
    // it used before). The VM's zlib always rejected it.
    test('reads input with data after the compressed stream as package:archive does', () async {
      final compressed = archive_impl.gzipEncode(samples['text']!);
      final trailing = Uint8List.fromList([...compressed, 0, 0, 0, 0]);
      expect(await gzipDecodeAsync(trailing), archive_impl.gzipDecode(trailing));
    }, testOn: 'browser');

    test('rejects input that is not gzip', () async {
      await expectLater(gzipDecodeAsync(Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8])), throwsA(anything));
    });
  });

  group('archive implementation', () {
    samples.forEach((name, bytes) {
      test('round trip: $name', () {
        expect(archive_impl.gzipDecode(archive_impl.gzipEncode(bytes)), bytes);
      });
      test('default implementation reads what archive writes: $name', () {
        expect(gzipDecode(archive_impl.gzipEncode(bytes)), bytes);
      });
      test('archive reads what the default implementation writes: $name', () {
        expect(archive_impl.gzipDecode(gzipEncode(bytes)), bytes);
      });
    });
  });
}
