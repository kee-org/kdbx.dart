import 'dart:io';

import 'package:kdbx/src/utils/xml_parser.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

/// [parseXmlDocument] must give exactly the tree that `XmlDocument.parse` gives (and the same error for input that it
/// rejects), because the vault model keeps the parsed nodes and writes them back when saving.
void main() {
  /// Every node's type, name, attributes (with their quotes), text and self-closing flag, in order
  List<String> describe(XmlNode node) {
    final out = <String>[];
    void visit(XmlNode n, int depth) {
      final pad = ' ' * depth;
      switch (n) {
        case XmlElement():
          final attributes = n.attributes.map((a) => '${a.name.qualified}=${a.attributeType.name}:${a.value}').join(',');
          out.add('${pad}E ${n.name.qualified} [$attributes] selfClosing=${n.isSelfClosing}');
        case XmlDeclaration():
          out.add('${pad}D ${n.attributes.map((a) => '${a.name.qualified}=${a.attributeType.name}:${a.value}').join(',')}');
        case XmlText():
          out.add('${pad}T ${n.value.codeUnits}');
        case XmlCDATA():
          out.add('${pad}C ${n.value}');
        case XmlComment():
          out.add('$pad! ${n.value}');
        case XmlProcessing():
          out.add('$pad? ${n.target} ${n.value}');
        case XmlDocument():
          out.add('${pad}doc');
        default:
          out.add('$pad${n.runtimeType} ${n.toXmlString()}');
      }
      for (final child in n.children) {
        visit(child, depth + 1);
      }
    }

    visit(node, 0);
    return out;
  }

  void expectSameAsPackage(String input, {String? reason}) {
    final expected = XmlDocument.parse(input);
    final actual = parseXmlDocument(input);
    expect(describe(actual), describe(expected), reason: reason);
    expect(actual.toXmlString(), expected.toXmlString(), reason: reason);
  }

  test('every golden vault XML parses to the same tree, without falling back to package:xml', () {
    xmlParserFallbacks = 0;
    final files = Directory('test/xml_golden').listSync().whereType<File>().where((f) => f.path.endsWith('.xml'));
    expect(files, isNotEmpty);
    for (final file in files) {
      expectSameAsPackage(file.readAsStringSync(), reason: file.path);
    }
    expect(xmlParserFallbacks, 0);
  });

  test('a KeePass style document (indented, CRLF, declaration) parses to the same tree', () {
    xmlParserFallbacks = 0;
    expectSameAsPackage('<?xml version="1.0" encoding="utf-8" standalone="yes"?>\r\n'
        '<KeePassFile>\r\n\t<Meta>\r\n\t\t<Generator>KeePass</Generator>\r\n\t\t<Empty></Empty>\r\n\t\t<Self />\r\n'
        '\t</Meta>\r\n\t<Root>\r\n\t\t<Group>\r\n\t\t\t<Entry>\r\n\t\t\t\t<String>\r\n\t\t\t\t\t<Key>Password</Key>\r\n'
        '\t\t\t\t\t<Value Protected="True">c2VjcmV0</Value>\r\n\t\t\t\t</String>\r\n\t\t\t</Entry>\r\n\t\t</Group>\r\n'
        '\t</Root>\r\n</KeePassFile>\r\n');
    expect(xmlParserFallbacks, 0);
  });

  test('awkward but valid input parses to the same tree', () {
    const inputs = [
      '<a/>',
      '<a></a>',
      '<a>text</a>',
      '<a> </a>',
      '﻿<a/>',
      '  <a/>  ',
      '<!-- before --><a/><!-- after -->',
      "<?xml version='1.0' encoding='utf-8'?><a/>",
      '<?xml version="1.0"?>\n<a/>\n',
      '<a b="1" c=\'2\' d = "3"\n\te="4"/>',
      '<a b="x &lt; &gt; &amp; &quot; &apos; y">&lt;&gt;&amp;&quot;&apos;</a>',
      '<a>&#10;&#x1F600;&#X41;&#0065;</a>',
      '<a>&unknown; &amp &#xZZ; & alone &;</a>',
      '<a b="&unknown; &#10; & x"/>',
      '<a b="has < and > inside"/>',
      '<a><![CDATA[ <not> &amp; ]]></a>',
      '<a>x<![CDATA[y]]>z<!--c-->w</a>',
      '<p:a xmlns:p="urn:x" p:b="1"><p:c/></p:a>',
      '<a-b.c_d:e/>',
      '<a>emoji 😀 and accents é</a>',
      '<a>\r\nwindows\rold mac\nunix</a>',
      '<a><b><c><d/></c></b></a>',
    ];
    xmlParserFallbacks = 0;
    for (final input in inputs) {
      expectSameAsPackage(input, reason: input);
    }
    expect(xmlParserFallbacks, 0, reason: 'all of these are within what the fast path handles');
  });

  test('input that the fast path does not handle still parses as package:xml parses it', () {
    const inputs = [
      '<!DOCTYPE a><a/>',
      '<a b/>',
      '<a b=c/>',
      '<?pi data?><a/>',
      '<a><?pi  data ?></a>',
      '<ä/>',
      '<a ä="1"/>',
    ];
    for (final input in inputs) {
      expectSameAsPackage(input, reason: input);
    }
  });

  test('malformed input fails exactly as XmlDocument.parse fails', () {
    const inputs = [
      '',
      'text only',
      '<a>',
      '<a></b>',
      '</a>',
      '<a/><b/>',
      '<a b="1></a>',
      '<a><!-- unclosed </a>',
      '<a/><?xml version="1.0"?>',
      '<1a/>',
      '<a b="1"c="2"/>',
    ];
    for (final input in inputs) {
      Object? expected;
      try {
        XmlDocument.parse(input);
      } on Object catch (e) {
        expected = e;
      }
      Object? actual;
      try {
        parseXmlDocument(input);
      } on Object catch (e) {
        actual = e;
      }
      expect(actual?.runtimeType, expected?.runtimeType, reason: input);
      expect(actual?.toString(), expected?.toString(), reason: input);
    }
  });
}
