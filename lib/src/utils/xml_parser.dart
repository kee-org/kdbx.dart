import 'package:kdbx/src/kdbx_progress.dart';
import 'package:meta/meta.dart';
import 'package:xml/xml.dart';

/// Parses [input] into the same tree as `XmlDocument.parse(input)`, but several times faster for the large documents
/// of a vault.
///
/// It handles what KeePass and other apps write: an XML declaration, elements with quoted attributes and ASCII names,
/// text with the five predefined entities and character references (decoded by package:xml's own entity mapping),
/// CDATA and comments. Anything else (a DOCTYPE, an unquoted attribute, an unusual name or any error) is left to
/// `XmlDocument.parse`, which then gives exactly its usual result, error included. test/xml_parser_test.dart checks
/// that the trees are the same.
XmlDocument parseXmlDocument(String input) {
  try {
    return _FastXmlParser(input).parse();
  } on Object {
    // Not what we expect a vault to contain, or not well-formed: package:xml decides
    xmlParserFallbacks++;
    return XmlDocument.parse(input);
  }
}

/// [parseXmlDocument] in slices of work, between which [stage] pauses. The result (or error) is the same.
Future<XmlDocument> parseXmlDocumentInSlices(
    String input, KdbxProgressStage stage) async {
  stage.begin();
  final parser = _FastXmlParser(input);
  XmlDocument document;
  try {
    // A few hundred nodes take well under a millisecond, so checking the time between them is enough
    while (!parser.parseSome(256)) {
      if (stage.due) {
        await stage.pause(parser.position, input.length);
      }
    }
    document = parser.finish();
  } on Object {
    // As in [parseXmlDocument]: package:xml decides
    xmlParserFallbacks++;
    document = XmlDocument.parse(input);
  }
  stage.end();
  return document;
}

/// How many documents [parseXmlDocument] has left to package:xml, so that tests can check that vaults take the fast way
@visibleForTesting
int xmlParserFallbacks = 0;

class _Unsupported implements Exception {
  const _Unsupported();
}

const _unsupported = _Unsupported();

const _gt = 0x3E; // >
const _slash = 0x2F; // /
const _question = 0x3F; // ?
const _bang = 0x21; // !
const _equals = 0x3D; // =
const _doubleQuote = 0x22; // "
const _singleQuote = 0x27; // '
const _ampersand = 0x26; // &

class _FastXmlParser {
  _FastXmlParser(this.input);

  final String input;
  int position = 0;

  final document = XmlDocument();
  final stack = <XmlElement>[];
  var rootSeen = false;
  var declarationSeen = false;
  var anythingSeen = false;

  XmlDocument parse() {
    parseSome(-1);
    return finish();
  }

  /// The document, once [parseSome] has parsed all of the input
  XmlDocument finish() {
    if (stack.isNotEmpty || !rootSeen) {
      throw _unsupported;
    }
    return document;
  }

  void add(XmlNode node) {
    if (stack.isEmpty) {
      document.children.add(node);
    } else {
      stack.last.children.add(node);
    }
  }

  /// Parses up to [steps] nodes (all of them if negative). Returns whether all of the input has been parsed.
  bool parseSome(int steps) {
    final length = input.length;
    var remaining = steps;
    while (position < length) {
      if (remaining-- == 0) {
        return false;
      }
      final next = input.indexOf('<', position);
      final textEnd = next < 0 ? length : next;
      if (textEnd > position) {
        add(XmlText(_decode(input.substring(position, textEnd))));
        anythingSeen = true;
        position = textEnd;
        continue;
      }
      // At a '<'
      final kind = position + 1 < length ? input.codeUnitAt(position + 1) : -1;
      if (kind == _slash) {
        // End tag
        position += 2;
        final name = _name();
        _skipSpace();
        _expect(_gt);
        if (stack.isEmpty || stack.last.name.qualified != name) {
          throw _unsupported;
        }
        final element = stack.removeLast();
        element.isSelfClosing = element.children.isNotEmpty;
      } else if (kind == _bang) {
        if (input.startsWith('<!--', position)) {
          final end = input.indexOf('-->', position + 4);
          if (end < 0) {
            throw _unsupported;
          }
          add(XmlComment(input.substring(position + 4, end)));
          position = end + 3;
        } else if (input.startsWith('<![CDATA[', position)) {
          final end = input.indexOf(']]>', position + 9);
          if (end < 0) {
            throw _unsupported;
          }
          add(XmlCDATA(input.substring(position + 9, end)));
          position = end + 3;
        } else {
          // DOCTYPE
          throw _unsupported;
        }
        anythingSeen = true;
      } else if (kind == _question) {
        if (input.startsWith('<?xml', position) &&
            position + 5 < length &&
            _isSpace(input.codeUnitAt(position + 5))) {
          // The XML declaration: only first, and only once
          if (declarationSeen || anythingSeen || stack.isNotEmpty) {
            throw _unsupported;
          }
          position += 5;
          final attributes = _attributes();
          _skipSpace();
          if (!input.startsWith('?>', position)) {
            throw _unsupported;
          }
          position += 2;
          add(XmlDeclaration(attributes));
          declarationSeen = true;
        } else {
          // Other processing instructions: not in vaults
          throw _unsupported;
        }
        anythingSeen = true;
      } else {
        // Start tag
        position += 1;
        final name = _name();
        final attributes = _attributes();
        _skipSpace();
        var selfClosing = false;
        if (position < length && input.codeUnitAt(position) == _slash) {
          selfClosing = true;
          position++;
        }
        _expect(_gt);
        if (stack.isEmpty) {
          if (rootSeen) {
            throw _unsupported;
          }
          rootSeen = true;
        }
        final element = XmlElement(XmlName.fromString(name), attributes);
        add(element);
        if (!selfClosing) {
          stack.add(element);
        }
        anythingSeen = true;
      }
    }
    return true;
  }

  /// A name made of the characters that the names in a vault use: ASCII letters, digits, `_`, `-`, `.` and `:`.
  /// Anything else (non-ASCII names follow detailed rules) is left to package:xml.
  String _name() {
    final start = position;
    final length = input.length;
    while (position < length) {
      final unit = input.codeUnitAt(position);
      if ((unit >= 0x61 && unit <= 0x7A) || // a-z
          (unit >= 0x41 && unit <= 0x5A) || // A-Z
          (unit >= 0x30 && unit <= 0x39) || // 0-9
          unit == 0x5F || // _
          unit == 0x2D || // -
          unit == 0x2E || // .
          unit == 0x3A) {
        position++;
      } else {
        break;
      }
    }
    if (position == start) {
      throw _unsupported;
    }
    final first = input.codeUnitAt(start);
    // A name cannot start with a digit, '-' or '.'
    if ((first >= 0x30 && first <= 0x39) || first == 0x2D || first == 0x2E) {
      throw _unsupported;
    }
    return input.substring(start, position);
  }

  /// Attributes, each preceded by white space, with a quoted value
  List<XmlAttribute> _attributes() {
    List<XmlAttribute>? attributes;
    final length = input.length;
    while (true) {
      final before = position;
      _skipSpace();
      if (position >= length) {
        throw _unsupported;
      }
      final unit = input.codeUnitAt(position);
      if (unit == _gt || unit == _slash || unit == _question) {
        return attributes ?? const [];
      }
      // An attribute must be separated from what came before by white space
      if (position == before) {
        throw _unsupported;
      }
      final name = _name();
      _skipSpace();
      _expect(_equals);
      _skipSpace();
      if (position >= length) {
        throw _unsupported;
      }
      final quote = input.codeUnitAt(position);
      if (quote != _doubleQuote && quote != _singleQuote) {
        throw _unsupported;
      }
      final end = input.indexOf(String.fromCharCode(quote), position + 1);
      if (end < 0) {
        throw _unsupported;
      }
      final value = _decode(input.substring(position + 1, end));
      position = end + 1;
      (attributes ??= []).add(XmlAttribute(
        XmlName.fromString(name),
        value,
        quote == _doubleQuote
            ? XmlAttributeType.DOUBLE_QUOTE
            : XmlAttributeType.SINGLE_QUOTE,
      ));
    }
  }

  void _skipSpace() {
    final length = input.length;
    while (position < length && _isSpace(input.codeUnitAt(position))) {
      position++;
    }
  }

  void _expect(int unit) {
    if (position >= input.length || input.codeUnitAt(position) != unit) {
      throw _unsupported;
    }
    position++;
  }

  static bool _isSpace(int unit) =>
      unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D;

  /// Entities are decoded by package:xml itself, so that they mean exactly what they do there
  static String _decode(String raw) => raw.codeUnits.contains(_ampersand)
      ? defaultEntityMapping.decode(raw)
      : raw;
}
