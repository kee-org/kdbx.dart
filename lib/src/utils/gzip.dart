import 'dart:typed_data';

import 'gzip_archive.dart'
    if (dart.library.io) 'gzip_io.dart'
    if (dart.library.js_interop) 'gzip_web.dart' as impl;

/// gzip helpers that work on every platform. `dart:io` is not available on the web so the pure Dart implementation from
/// `package:archive` is used there for the synchronous functions.
Uint8List gzipEncode(Uint8List bytes) => impl.gzipEncode(bytes);

Uint8List gzipDecode(Uint8List bytes) => impl.gzipDecode(bytes);

/// The fastest gzip compression of the platform: in a browser, its own `CompressionStream`, many times faster than
/// the pure Dart implementation (and it does not block the page for all of the time).
Future<Uint8List> gzipEncodeAsync(Uint8List bytes) => impl.gzipEncodeAsync(bytes);

/// The fastest gzip decompression of the platform: in a browser, its own `DecompressionStream`.
Future<Uint8List> gzipDecodeAsync(Uint8List bytes) => impl.gzipDecodeAsync(bytes);
