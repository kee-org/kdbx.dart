import 'dart:convert';
import 'dart:typed_data';

import 'package:kdbx/src/kdbx_header.dart';
import 'package:kdbx/src/kdbx_xml.dart';
import 'package:kdbx/src/utils/byte_utils.dart';
import 'package:kdbx/src/utils/gzip.dart';
import 'package:quiver/core.dart';
import 'package:xml/xml.dart';

class KdbxBinary {
  KdbxBinary(
      {required this.isInline, required this.isProtected, required this.value});
  final bool isInline;
  final bool isProtected;
  final Uint8List value;
  int? _valueHashCode;

  static KdbxBinary readBinaryInnerHeader(InnerHeaderField field) {
    final flags = field.bytes[0];
    final isProtected = flags & 0x01 == 0x01;
    final value = Uint8List.sublistView(field.bytes, 1);
    return KdbxBinary(
      isInline: false,
      isProtected: isProtected,
      value: value,
    );
  }

  int get valueHashCode => _valueHashCode ??= hashObjects(value);

  /// Whether [other] holds the same bytes. The hash only rules out most
  /// differences quickly: different values can have the same hash.
  bool valueEqual(KdbxBinary other) =>
      valueHashCode == other.valueHashCode && ByteUtils.eq(value, other.value);

  InnerHeaderField writeToInnerHeader() {
    final writer = WriterHelper();
    final flags = isProtected ? 0x01 : 0x00;
    writer.writeUint8(flags);
    writer.writeBytes(value);
    return InnerHeaderField(
        InnerHeaderFields.Binary, writer.output.takeBytes());
  }

  static KdbxBinary readBinaryXml(XmlElement valueNode,
      {required bool isInline}) {
    final isProtected = valueNode.getAttributeBool(KdbxXml.ATTR_PROTECTED);
    final isCompressed = valueNode.getAttributeBool(KdbxXml.ATTR_COMPRESSED);
    var value = base64.decode(valueNode.text.trim());
    if (isCompressed) {
      value = gzipDecode(value);
    }
    return KdbxBinary(
      isInline: isInline,
      isProtected: isProtected,
      value: value,
    );
  }

  void saveToXml(XmlElement valueNode) {
    final content = base64.encode(gzipEncode(value));
    valueNode.addAttributeBool(KdbxXml.ATTR_PROTECTED, isProtected);
    valueNode.addAttributeBool(KdbxXml.ATTR_COMPRESSED, true);
    valueNode.children.add(XmlText(content));
  }
}
