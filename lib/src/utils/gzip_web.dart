import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'gzip_archive.dart' as archive;

// The synchronous functions have no browser equivalent: the pure Dart implementation
Uint8List gzipEncode(Uint8List bytes) => archive.gzipEncode(bytes);

Uint8List gzipDecode(Uint8List bytes) => archive.gzipDecode(bytes);

/// Every current browser has them (Chrome 80, Firefox 113, Safari 16.4); older ones use the pure Dart implementation
final bool _hasCompressionStreams =
    globalContext.has('CompressionStream') && globalContext.has('DecompressionStream');

Future<Uint8List> gzipEncodeAsync(Uint8List bytes) async {
  if (!_hasCompressionStreams) {
    return archive.gzipEncode(bytes);
  }
  return _transform(bytes, _CompressionStream('gzip'));
}

Future<Uint8List> gzipDecodeAsync(Uint8List bytes) async {
  if (!_hasCompressionStreams) {
    return archive.gzipDecode(bytes);
  }
  try {
    return await _transform(bytes, _DecompressionStream('gzip'));
  } on Object {
    // package:archive returns nothing at all for input that is not gzip, where the browser fails as the VM does
    if (bytes.length < 2 || bytes[0] != 0x1F || bytes[1] != 0x8B) {
      rethrow;
    }
    // The browser rejects some gzip input that package:archive reads (data after the end of the compressed stream,
    // for example)
    return archive.gzipDecode(bytes);
  }
}

Future<Uint8List> _transform(Uint8List bytes, JSObject transformStream) async {
  final input = _Blob([bytes.toJS].toJS).stream();
  final buffer = await _Response(input.pipeThrough(transformStream)).arrayBuffer().toDart;
  return buffer.toDart.asUint8List();
}

@JS('CompressionStream')
extension type _CompressionStream._(JSObject _) implements JSObject {
  external factory _CompressionStream(String format);
}

@JS('DecompressionStream')
extension type _DecompressionStream._(JSObject _) implements JSObject {
  external factory _DecompressionStream(String format);
}

@JS('Blob')
extension type _Blob._(JSObject _) implements JSObject {
  external factory _Blob(JSArray<JSAny> parts);

  external _ReadableStream stream();
}

extension type _ReadableStream._(JSObject _) implements JSObject {
  external _ReadableStream pipeThrough(JSObject transformStream);
}

@JS('Response')
extension type _Response._(JSObject _) implements JSObject {
  external factory _Response(_ReadableStream body);

  external JSPromise<JSArrayBuffer> arrayBuffer();
}
