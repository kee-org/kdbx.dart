import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:kdbx/src/internal/consts.dart';
import 'package:kdbx/src/internal/crypto_utils.dart';
import 'package:kdbx/src/kdbx_exceptions.dart';
import 'package:kdbx/src/utils/byte_utils.dart';
import 'package:kdbx/src/utils/gzip.dart';
import 'package:pointycastle/export.dart';

/// The cipher and keys for the outer layers of a KDBX 4 body. Plain data, so it can be sent to another isolate.
class KdbxBodyParams {
  const KdbxBodyParams({
    required this.cipher,
    required this.cipherKey,
    required this.iv,
    required this.hmacKey,
    required this.compressed,
  });

  final Cipher cipher;

  /// The 32 byte key for [cipher]
  final Uint8List cipherKey;

  /// The header's encryption IV: 16 bytes for AES, 12 for ChaCha20
  final Uint8List iv;

  /// The 64 byte HMAC key that the key of each block's HMAC is derived from
  final Uint8List hmacKey;

  /// Whether the content is gzip compressed
  final bool compressed;
}

/// The byte work of a KDBX 4 body, around the inner header and XML that [KdbxFormat] builds and reads: gzip
/// compression, encryption with the header's cipher, and the HMAC-SHA256 block stream that protects it.
///
/// It is all independent of the vault's model, so an app can do it elsewhere: in a Web Worker with the browser's own
/// gzip and WebCrypto, or in another isolate. [DartKdbxBodyTransformer] does it in Dart on the calling isolate.
abstract class KdbxBodyTransformer {
  const KdbxBodyTransformer();

  /// Compresses (if [KdbxBodyParams.compressed]), encrypts and writes [content] as an HMAC block stream
  Future<Uint8List> encode(Uint8List content, KdbxBodyParams params);

  /// Checks and reads the HMAC block stream [blocks], decrypts and decompresses it. Throws
  /// [KdbxCorruptedFileException] if a block's HMAC does not match.
  Future<Uint8List> decode(Uint8List blocks, KdbxBodyParams params);
}

/// [KdbxBodyTransformer] in Dart, on the calling isolate. Compression uses the platform's fastest gzip
/// ([gzipEncodeAsync]); the static `*Sync` functions use only synchronous code, for running in another isolate.
class DartKdbxBodyTransformer extends KdbxBodyTransformer {
  const DartKdbxBodyTransformer();

  @override
  Future<Uint8List> encode(Uint8List content, KdbxBodyParams params) async {
    final compressed = params.compressed ? await gzipEncodeAsync(content) : content;
    return hmacBlocksEncode(params.hmacKey, transform(compressed, params, encrypt: true));
  }

  @override
  Future<Uint8List> decode(Uint8List blocks, KdbxBodyParams params) async {
    final decrypted = transform(hmacBlocksDecode(params.hmacKey, blocks), params, encrypt: false);
    return params.compressed ? await gzipDecodeAsync(decrypted) : decrypted;
  }

  static Uint8List encodeSync(Uint8List content, KdbxBodyParams params) {
    final compressed = params.compressed ? gzipEncode(content) : content;
    return hmacBlocksEncode(params.hmacKey, transform(compressed, params, encrypt: true));
  }

  static Uint8List decodeSync(Uint8List blocks, KdbxBodyParams params) {
    final decrypted = transform(hmacBlocksDecode(params.hmacKey, blocks), params, encrypt: false);
    return params.compressed ? gzipDecode(decrypted) : decrypted;
  }

  /// Encrypts or decrypts [data] with the cipher of [params]: AES-256-CBC with PKCS#7 padding, or ChaCha20
  static Uint8List transform(Uint8List data, KdbxBodyParams params, {required bool encrypt}) {
    switch (params.cipher) {
      case Cipher.aes:
        final cipher = CBCBlockCipher(AESEngine())
          ..init(encrypt, ParametersWithIV(KeyParameter(params.cipherKey), params.iv));
        if (encrypt) {
          return AesHelper.processBlocks(cipher, AesHelper.pad(data, cipher.blockSize));
        }
        return AesHelper.unpad(AesHelper.processBlocks(cipher, data));
      case Cipher.chaCha20:
        final engine = ChaCha7539Engine()
          ..init(encrypt, ParametersWithIV(KeyParameter(params.cipherKey), params.iv));
        return engine.process(data);
    }
  }

  static const blockSize = 1024 * 1024;

  /// Splits [data] into blocks of at most [blockSize], each preceded by its HMAC and length, and ends the stream with
  /// an empty block
  static Uint8List hmacBlocksEncode(Uint8List hmacKey, Uint8List data) {
    final writer = WriterHelper();
    var blockIndex = 0;
    var offset = 0;
    while (true) {
      final end = offset + blockSize < data.length ? offset + blockSize : data.length;
      final blockData = Uint8List.sublistView(data, offset, end);
      writer.writeBytes(_hmacForBlock(hmacKey, blockIndex, blockData));
      writer.writeUint32(blockData.length);
      if (blockData.isEmpty) {
        return writer.output.toBytes();
      }
      writer.writeBytes(blockData);
      offset = end;
      blockIndex++;
    }
  }

  /// Checks every block of [blocks] against its HMAC and joins their data
  static Uint8List hmacBlocksDecode(Uint8List hmacKey, Uint8List blocks) {
    final reader = ReaderHelper(blocks);
    final output = BytesBuilder(copy: false);
    var blockIndex = 0;
    while (true) {
      final blockHash = reader.readBytes(32);
      final blockLength = reader.readUint32();
      final blockBytes = reader.readBytes(blockLength);
      if (!ByteUtils.eq(blockHash, _hmacForBlock(hmacKey, blockIndex, blockBytes))) {
        throw KdbxCorruptedFileException('Invalid hash block.');
      }
      if (blockLength < 1) {
        return output.takeBytes();
      }
      output.add(blockBytes);
      blockIndex++;
    }
  }

  static Uint8List _hmacForBlock(Uint8List hmacKey, int blockIndex, Uint8List blockData) {
    final blockKey = crypto.sha512
        .convert((WriterHelper()
              ..writeUint64(blockIndex)
              ..writeBytes(hmacKey))
            .output
            .toBytes())
        .bytes;
    final hmac = crypto.Hmac(crypto.sha256, blockKey);
    final prefix = (WriterHelper()
          ..writeUint64(blockIndex)
          ..writeInt32(blockData.length))
        .output
        .toBytes();
    final sink = _DigestSink();
    hmac.startChunkedConversion(sink)
      ..add(prefix)
      ..add(blockData)
      ..close();
    return Uint8List.fromList(sink.value.bytes);
  }
}

class _DigestSink implements Sink<crypto.Digest> {
  late crypto.Digest value;

  @override
  void add(crypto.Digest data) {
    value = data;
  }

  @override
  void close() {}
}
