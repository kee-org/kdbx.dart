import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:collection/collection.dart' show IterableExtension;
import 'package:kdbx/src/kdbx_consts.dart';
import 'package:kdbx/src/kdbx_exceptions.dart';
import 'package:kdbx/src/kdbx_format.dart';
import 'package:kdbx/src/kdbx_object.dart';
import 'package:kdbx/src/utils/byte_utils.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:xml/xml.dart';

final _logger = Logger('kdbx_xml');

class KdbxXml {
  static const NODE_STRING = 'String';
  static const NODE_KEY = 'Key';
  static const NODE_VALUE = 'Value';
  static const ATTR_PROTECTED = 'Protected';
  static const ATTR_COMPRESSED = 'Compressed';
  static const NODE_GROUP = 'Group';
  static const NODE_DELETED_OBJECT = 'DeletedObject';
  static const NODE_DELETED_OBJECTS = 'DeletedObjects';
  static const NODE_HISTORY = 'History';
  static const NODE_BINARIES = 'Binaries';
  static const ATTR_ID = 'ID';
  static const NODE_BINARY = 'Binary';
  static const ATTR_REF = 'Ref';
  static const NODE_PREVIOUS_PARENT_GROUP = 'PreviousParentGroup';
  static const NODE_CUSTOM_ICONS = 'CustomIcons';
  static const NODE_CUSTOM_DATA = 'CustomData';
  static const NODE_QUALITY_CHECK = 'QualityCheck';
  static const NODE_OVERRIDE_URL = 'OverrideURL';
  static const NODE_BACKGROUND_COLOR = 'BackgroundColor';
  static const NODE_FOREGROUND_COLOR = 'ForegroundColor';
  static const NODE_TAGS = 'Tags';
  static const NODE_LAST_MODIFICATION_TIME = 'LastModificationTime';

  /// CustomIcons >> Icon
  static const NODE_ICON = 'Icon';

  /// CustomIcons >> Icon >> Data
  static const NODE_DATA = 'Data';

  /// CustomIcons >> Icon >> Name
  static const NODE_NAME = 'Name';

  /// Used for objects UUID and CustomIcons
  static const NODE_UUID = 'UUID';

  static const NODE_CUSTOM_DATA_ITEM = 'Item';

  static const String VALUE_TRUE = 'True';
  static const String VALUE_FALSE = 'False';
}

extension XmlElementKdbx on XmlElement {
  bool getAttributeBool(String name) =>
      getAttribute(name)?.toLowerCase() == 'true';

  /// The same as `getAttribute(name)` (an attribute whose qualified name is [name]), without the general lookup that
  /// is slow when it runs for every value in a large vault
  String? attributeValue(String name) {
    for (final attribute in attributes) {
      if (attribute.name.qualified == name) {
        return attribute.value;
      }
    }
    return null;
  }

  /// The same as `innerText` (and the deprecated `text`): the text of every text and CDATA node below this one, joined.
  /// The usual element holds a single text node, which is returned without walking the tree.
  String get textContent {
    final children = this.children;
    if (children.isEmpty) {
      return '';
    }
    if (children.length == 1) {
      final child = children.first;
      if (child is XmlText) {
        return child.value;
      }
      if (child is XmlCDATA) {
        return child.value;
      }
    }
    return innerText;
  }

  void addAttribute(String name, String value) =>
      attributes.add(XmlAttribute(XmlName(name), value));

  void addAttributeBool(String name, bool value) =>
      addAttribute(name, value ? KdbxXml.VALUE_TRUE : KdbxXml.VALUE_FALSE);
}

abstract class KdbxSubNode<T> {
  KdbxSubNode(this.node, this.name);

  final KdbxNode node;
  final String name;

  T get();

  bool set(T value);

  void remove() {
    node.modify(() {
      node.node.children.removeElementsByName(name);
    });
  }
}

extension on List<XmlNode> {
  void removeElementsByName(String name) {
    removeWhere(
        (element) => element is XmlElement && element.name.local == name);
  }
}

abstract class KdbxSubTextNode<T> extends KdbxSubNode<T?> {
  KdbxSubTextNode(super.node, super.name);

  void Function()? _onModify;

  @protected
  String? encode(T value);

  @protected
  T decode(String value);

  XmlElement? _opt(String nodeName) =>
      node.node.findElements(nodeName).singleWhereOrNull((x) => true);

  void setOnModifyListener(void Function() onModify) {
    _onModify = onModify;
  }

  @override
  T? get() {
    final textValue = _opt(name)?.text;
    if (textValue == null) {
      return null;
    }
    return decode(textValue);
  }

  @override
  bool set(T? value, {bool force = false}) {
    if (get() == value && force != true) {
      return false;
    }
    node.modify(() {
      final el =
          node.node.findElements(name).singleWhere((x) => true, orElse: () {
        final el = XmlElement(XmlName(name));
        node.node.children.add(el);
        return el;
      });
      el.children.clear();
      if (value == null) {
        return;
      }
      final stringValue = encode(value);
      if (stringValue == null) {
        return;
      }
      el.children.add(XmlText(stringValue));
    });
    _onModify?.call();
    return true;
  }

  @override
  String toString() {
    return '$runtimeType{${_opt(name)?.text}}';
  }

  void upgrade() {
    final T? value = get();
    if (value != null) {
      _opt(name)?.innerText = encode(value) ?? '';
    }
  }
}

class IntNode extends KdbxSubTextNode<int?> {
  IntNode(super.node, super.name);

  @override
  int? decode(String value) => int.tryParse(value);

  @override
  String encode(int? value) => value.toString();
}

class StringNode extends KdbxSubTextNode<String> {
  StringNode(super.node, super.name);

  @override
  String decode(String value) => value;

  @override
  String encode(String value) => value;
}

class StringListNode extends KdbxSubTextNode<List<String>> {
  StringListNode(super.node, super.name);

  @override
  List<String> decode(String value) {
    if (value.isEmpty) {
      return [];
    }
    return value.split(RegExp(r'[,;:]'));
  }

  @override
  String encode(List<String> value) {
    return value.join(',');
  }
}

class Base64Node extends KdbxSubTextNode<ByteBuffer> {
  Base64Node(super.node, super.name);

  @override
  ByteBuffer decode(String value) => base64.decode(value).buffer;

  @override
  String encode(ByteBuffer value) => base64.encode(value.asUint8List());
}

class UuidNode extends KdbxSubTextNode<KdbxUuid> {
  UuidNode(super.node, super.name);

  /// Null if the element is missing or has no value. Setting a UUID to null
  /// leaves an empty element behind, and other applications may write one.
  @override
  KdbxUuid? get() {
    final value = super.get();
    return value == null || value.uuid.isEmpty ? null : value;
  }

  /// For the UUID that identifies an object, which must have an element. An
  /// empty one is returned as it is.
  KdbxUuid getRequired() => super.get()!;

  @override
  KdbxUuid decode(String value) => KdbxUuid(value);

  @override
  String encode(KdbxUuid value) => value.uuid;
}

class IconNode extends KdbxSubTextNode<KdbxIcon> {
  IconNode(super.node, super.name);

  @override
  KdbxIcon decode(String value) => KdbxIcon.values[int.tryParse(value) ?? 0];

  @override
  String encode(KdbxIcon value) => value.index.toString();
}

// _rgb is a 6 digit hex string
class KdbxColor {
  const KdbxColor._fromRgbCode(this._rgb) : assert(_rgb != '');
  const KdbxColor._nullColor() : _rgb = '';

  factory KdbxColor.parse(String rgb) => rgb.isEmpty
      ? nullColor
      : KdbxColor._fromRgbCode(rgb.replaceFirst('#', ''));

  static const nullColor = KdbxColor._nullColor();

  final String _rgb;

  String get rgb => _rgb;
  bool get isNull => this == nullColor;
}

// Tolerates 6 digit hex strings but outputs more-compatible 7 char strings with leading #
class ColorNode extends KdbxSubTextNode<KdbxColor> {
  ColorNode(super.node, super.name);

  @override
  KdbxColor decode(String value) => KdbxColor.parse(value);

  @override
  String encode(KdbxColor value) => value.isNull ? '' : '#${value._rgb}';
}

class NullableBooleanNode extends KdbxSubTextNode<bool?> {
  NullableBooleanNode(super.node, super.name);

  @override
  bool? decode(String value) {
    switch (value.toLowerCase()) {
      case 'null':
        return null;
      case '':
        return null;
      case 'true':
        return true;
      case 'yes':
        return true;
      case '1':
        return true;
      case 'enabled':
        return true;
      case 'checked':
        return true;
      case 'false':
        return false;
    }
    throw KdbxCorruptedFileException('Invalid boolean value $value for $name');
  }

  @override
  String encode(bool? value) =>
      value != null ? (value ? 'true' : 'false') : 'null';
}

class DateTimeUtcNode extends KdbxSubTextNode<DateTime?> {
  DateTimeUtcNode(KdbxNodeContext super.node, super.name);

  KdbxReadWriteContext get _ctx => (node as KdbxNodeContext).ctx;
  static final minDate = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  bool isAfter(DateTimeUtcNode other) =>
      (get() ?? minDate).isAfter(other.get() ?? minDate);

  void setToNow() {
    set(clock.now().toUtc());
  }

  @override
  DateTime? decode(String value) {
    if (value.isEmpty) {
      _logger.warning('time contains empty string. $name');
      return null;
    }
    try {
      if (value.contains(':')) {
        return DateTime.parse(value);
      }
      // kdbx 4.x uses base64 encoded date.
      return DateTimeUtils.fromBase64(value);
    } catch (e, stackTrace) {
      _logger.severe(
          'Error while parsing time for {$name}: {$value}', e, stackTrace);
      rethrow;
    }
  }

  @override
  String encode(DateTime? value) {
    assert(value!.isUtc);
    if (_ctx.versionMajor >= 4) {
      // for kdbx v4 we need to support binary/base64
      return DateTimeUtils.toBase64(value!);
    }
    return DateTimeUtils.toIso8601StringSeconds(value!);
  }
}

class XmlUtils {
  /// Every element below [node] whose qualified name is [name], in document order: the same as
  /// `node.findAllElements(name)`, without its general iterators, which are slow for a large vault
  static void forEachDescendantElement(
      XmlNode node, String name, void Function(XmlElement element) action) {
    for (final child in node.children) {
      if (child is XmlElement) {
        if (child.name.qualified == name) {
          action(child);
        }
        forEachDescendantElement(child, name, action);
      }
    }
  }

  static void removeChildrenByName(XmlNode node, String name) {
    node.children
        .removeWhere((node) => node is XmlElement && node.name.local == name);
  }

  static XmlElement createTextNode(String localName, String value) =>
      createNode(localName, [XmlText(value)]);

  static XmlElement createNode(
    String localName, [
    List<XmlNode> children = const [],
  ]) =>
      XmlElement(XmlName(localName))..children.addAll(children);
}

class DateTimeUtils {
  static const EpochSeconds = 62135596800;
  static String toBase64(DateTime dateTime) {
    final secondsFrom00 =
        (dateTime.millisecondsSinceEpoch ~/ 1000) + EpochSeconds;
    final encoded = base64
        .encode((WriterHelper()..writeUint64(secondsFrom00)).output.toBytes());

    return encoded;
  }

  static DateTime fromBase64(String value) {
    final decoded = base64.decode(value);

    final secondsFrom00 = ReaderHelper(decoded).readUint64();

    return DateTime.fromMillisecondsSinceEpoch(
        (secondsFrom00 - EpochSeconds) * 1000,
        isUtc: true);
  }

  static String toIso8601StringSeconds(DateTime dateTime) {
    final y = _fourDigits(dateTime.year);
    final m = _twoDigits(dateTime.month);
    final d = _twoDigits(dateTime.day);
    final h = _twoDigits(dateTime.hour);
    final min = _twoDigits(dateTime.minute);
    final sec = _twoDigits(dateTime.second);
    return '$y-$m-${d}T$h:$min:${sec}Z';
  }

  static String _fourDigits(int n) {
    final absN = n.abs();
    final sign = n < 0 ? '-' : '';
    // ignore: prefer_single_quotes
    if (absN >= 1000) {
      return '$n';
    }
    if (absN >= 100) {
      return '${sign}0$absN';
    }
    if (absN >= 10) {
      return '${sign}00$absN';
    }
    return '${sign}000$absN';
  }

  static String _twoDigits(int n) {
    if (n >= 10) {
      return '$n';
    }
    return '0$n';
  }
}
