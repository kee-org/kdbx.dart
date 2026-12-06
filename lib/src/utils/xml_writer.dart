import 'dart:convert';
import 'dart:typed_data';

import 'package:kdbx/src/kdbx_progress.dart';
import 'package:xml/xml.dart';

/// The elements that hold the many parts of a vault, which [writeXmlBytes] writes a part at a time
const _containers = {'KeePassFile', 'Root', 'Group'};

/// [writeXml] as UTF-8 bytes, in slices of work between which [stage] pauses: the children of the document, `Root`
/// and every `Group` (entries, mostly) are each written in one piece, with a pause after any of them when one is due.
/// The bytes are the same as `utf8.encode(writeXml(node))`.
Future<Uint8List> writeXmlBytes(XmlNode node, KdbxProgressStage stage) async {
  stage.begin();
  var total = 0;
  void count(XmlNode container) {
    for (final child in container.children) {
      total++;
      if (child is XmlElement && _containers.contains(child.name.qualified)) {
        count(child);
      }
    }
  }

  count(node);
  final bytes = BytesBuilder(copy: false);
  final buffer = StringBuffer();
  var done = 0;

  // Only ever between complete nodes, so a character is never split
  void flush() {
    if (buffer.isNotEmpty) {
      bytes.add(utf8.encode(buffer.toString()));
      buffer.clear();
    }
  }

  Future<void> writeChildren(XmlNode container) async {
    for (final child in container.children) {
      if (child is XmlElement && _containers.contains(child.name.qualified)) {
        _writeStartTag(buffer, child);
        await writeChildren(child);
        _writeEndTag(buffer, child);
      } else {
        _write(buffer, child);
      }
      done++;
      if (buffer.length > 1 << 16) {
        flush();
      }
      if (stage.due) {
        flush();
        await stage.pause(done, total);
      }
    }
  }

  if (node is XmlElement) {
    _writeStartTag(buffer, node);
    await writeChildren(node);
    _writeEndTag(buffer, node);
  } else {
    await writeChildren(node);
  }
  flush();
  stage.end();
  return bytes.takeBytes();
}

/// Writes [node] as text exactly as `node.toXmlString()` does, but faster for the large documents of a vault.
///
/// package:xml escapes every text and attribute value with a regular expression, even though almost none of them
/// contain a character that needs escaping. This checks the characters first and leaves the escaping to package:xml
/// only for the values that need it, so the result is the same. Node types other than those a vault is made of are
/// written by package:xml itself. test/xml_output_test.dart checks that the output does not change.
String writeXml(XmlNode node) {
  final buffer = StringBuffer();
  _write(buffer, node);
  return buffer.toString();
}

/// The start tag of [node], or all of it (exactly as [_write] writes it) when it has no children, in which case
/// [_writeEndTag] writes nothing
void _writeStartTag(StringBuffer buffer, XmlElement node) {
  if (node.children.isEmpty) {
    _write(buffer, node);
    return;
  }
  buffer
    ..write('<')
    ..write(node.name.qualified);
  _writeAttributes(buffer, node);
  buffer.write('>');
}

void _writeEndTag(StringBuffer buffer, XmlElement node) {
  if (node.children.isEmpty) {
    return;
  }
  buffer
    ..write('</')
    ..write(node.name.qualified)
    ..write('>');
}

void _writeAttributes(StringBuffer buffer, XmlElement node) {
  for (final attribute in node.attributes) {
    buffer
      ..write(' ')
      ..write(attribute.name.qualified)
      ..write('=');
    final value = attribute.value;
    if (attribute.attributeType == XmlAttributeType.DOUBLE_QUOTE &&
        !_needsEscaping(value, _attributeEscape)) {
      buffer
        ..write('"')
        ..write(value)
        ..write('"');
    } else {
      buffer.write(defaultEntityMapping.encodeAttributeValueWithQuotes(
          value, attribute.attributeType));
    }
  }
}

void _write(StringBuffer buffer, XmlNode node) {
  if (node is XmlElement) {
    final name = node.name.qualified;
    buffer
      ..write('<')
      ..write(name);
    _writeAttributes(buffer, node);
    final children = node.children;
    if (children.isEmpty && node.isSelfClosing) {
      buffer.write('/>');
      return;
    }
    buffer.write('>');
    for (final child in children) {
      _write(buffer, child);
    }
    buffer
      ..write('</')
      ..write(name)
      ..write('>');
  } else if (node is XmlText) {
    final value = node.value;
    buffer.write(_needsEscaping(value, _textEscape)
        ? defaultEntityMapping.encodeText(value)
        : value);
  } else if (node is XmlDocument) {
    for (final child in node.children) {
      _write(buffer, child);
    }
  } else {
    // Processing instructions, comments, CDATA: rare, so package:xml writes them
    buffer.write(node.toXmlString());
  }
}

/// Whether [value] has a character that package:xml would replace. [escape] marks the characters (below 0xA0) that
/// need escaping where the value is written. Every C0 and C1 control character that package:xml escapes is below 0xA0.
bool _needsEscaping(String value, List<bool> escape) {
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit < 0xA0 && escape[unit]) {
      return true;
    }
  }
  return false;
}

/// The control characters that package:xml writes as character references, in text and in attributes alike:
/// U+0001 to U+0008, U+000B, U+000C, U+000E to U+001F, U+007F to U+0084 and U+0086 to U+009F.
bool _isDiscouraged(int unit) =>
    (unit >= 0x01 && unit <= 0x08) ||
    unit == 0x0B ||
    unit == 0x0C ||
    (unit >= 0x0E && unit <= 0x1F) ||
    (unit >= 0x7F && unit <= 0x84) ||
    (unit >= 0x86 && unit <= 0x9F);

/// In text: `&`, `<`, the discouraged control characters, and `]` (package:xml escapes the `>` of `]]>`)
final List<bool> _textEscape = List.unmodifiable(List.generate(
    0xA0,
    (unit) =>
        unit == 0x26 || unit == 0x3C || unit == 0x5D || _isDiscouraged(unit)));

/// In double-quoted attributes: `"`, `&`, `<`, tab, line feed, carriage return and the discouraged control characters
final List<bool> _attributeEscape = List.unmodifiable(List.generate(
    0xA0,
    (unit) =>
        unit == 0x22 ||
        unit == 0x26 ||
        unit == 0x3C ||
        unit == 0x09 ||
        unit == 0x0A ||
        unit == 0x0D ||
        _isDiscouraged(unit)));
