import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:collection/collection.dart';
import 'package:kdbx/src/internal/extension_utils.dart';
import 'package:kdbx/src/kdbx_format.dart';
import 'package:kdbx/src/kdbx_object.dart';
import 'package:kdbx/src/kdbx_xml.dart';
import 'package:kdbx/src/kee_vault_model/browser_entry_settings_v1.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:quiver/check.dart';
import 'package:xml/xml.dart';

import '../kdbx.dart';

final _logger = Logger('kdbx.kdbx_entry');

class KdbxKeyCommon {
  static const KEY_TITLE = 'Title';
  static const KEY_URL = 'URL';
  static const KEY_USER_NAME = 'UserName';
  static const KEY_PASSWORD = 'Password';
  static const KEY_OTP = 'otp';
  static const KEY_NOTES = 'Notes';

  static const KdbxKey TITLE = KdbxKey._(KEY_TITLE, 'title');
  static const KdbxKey URL = KdbxKey._(KEY_URL, 'url');
  static const KdbxKey USER_NAME = KdbxKey._(KEY_USER_NAME, 'username');
  static const KdbxKey PASSWORD = KdbxKey._(KEY_PASSWORD, 'password');
  static const KdbxKey OTP = KdbxKey._(KEY_OTP, 'otp');
  static const KdbxKey NOTES = KdbxKey._(KEY_NOTES, 'notes');

  static const List<KdbxKey> all = [
    TITLE,
    URL,
    USER_NAME,
    PASSWORD,
    OTP,
    NOTES,
  ];
}

// this is called during initialization of [KdbxFormat] to make sure there are
// no typos in the constant declared above.
bool kdbxKeyCommonAssertConsistency() {
  assert((() {
    for (final key in KdbxKeyCommon.all) {
      assert(key.key.toLowerCase() == key._canonicalKey);
    }
    return true;
  })());
  return true;
}

/// Represents a case insensitive (but case preserving) key.
class KdbxKey {
  KdbxKey(this.key) : _canonicalKey = key.toLowerCase();
  const KdbxKey._(this.key, this._canonicalKey);

  final String key;
  final String _canonicalKey;

  @override
  bool operator ==(Object other) =>
      other is KdbxKey && _canonicalKey == other._canonicalKey;

  @override
  int get hashCode => _canonicalKey.hashCode;

  @override
  String toString() {
    return 'KdbxKey{key: $key}';
  }
}

extension KdbxEntryInternal on KdbxEntry {
  /// A copy of this entry in [otherGroup]'s file. It keeps this entry's UUID,
  /// unless [withNewUuid] gives it a random one or [asUuid] a specific one. A
  /// history item must have the UUID of the entry it belongs to, so a copy made
  /// for an entry's history passes that entry's UUID as [asUuid]. (The UUID is
  /// set here, before the times are copied, because setting it later would
  /// change the copy's modification time.)
  KdbxEntry cloneInto(KdbxGroup otherGroup,
          {bool toHistoryEntry = false,
          bool withNewUuid = false,
          KdbxUuid? asUuid}) =>
      KdbxEntry.create(
        otherGroup.file!,
        otherGroup,
        isHistoryEntry: toHistoryEntry,
      )
        ..forceSetUuid(asUuid ?? (withNewUuid ? KdbxUuid.random() : uuid))
        ..let(toHistoryEntry ? (x) => null : otherGroup.addEntry)
        .._overwriteFrom(
          OverwriteContext.noop,
          this,
          includeHistory: !toHistoryEntry,
        );

  List<KdbxSubNode<dynamic>> get _overwriteNodes => [
        ...objectNodes,
        foregroundColor,
        backgroundColor,
        overrideURL,
        qualityCheck,
      ];

  void _overwriteFrom(
    OverwriteContext overwriteContext,
    KdbxEntry other, {
    bool includeHistory = false,
  }) {
    // we only support overwriting history, if it is empty.
    // Throws exception if history is not empty and we have asked to include it
    checkArgument(!includeHistory || history.isEmpty,
        message:
            'We can only overwrite with history, if local history is empty.');
    overwriteSubNodesFrom(
      overwriteContext,
      _overwriteNodes,
      other._overwriteNodes,
    );
    // reset browserSettings for rebuild from potentially changed string
    _browserSettings = null;

    // overwrite all strings
    final stringsDiff = _diffMap(_strings, other._strings);
    if (stringsDiff.isNotEmpty) {
      overwriteContext.trackChange(this,
          node: 'strings', debug: 'changed: ${stringsDiff.join(',')}');
    }
    _strings.clear();
    _strings.addAll(other._strings);
    // overwrite all binaries
    final newBinaries = other._binaries.map((key, value) => MapEntry(
          key,
          ctx.findBinaryByValue(value) ??
              (value..let((that) => ctx.addBinary(that))),
        ));
    _binaries.clear();
    _binaries.addAll(newBinaries);
    // Dart doesn't know this is actually OK since it's an extension to a subclass
    // ignore: invalid_use_of_protected_member
    customData.overwriteFrom(other.customData);
    times.overwriteFrom(other.times);
    if (includeHistory) {
      // This entry's UUID, not the history item's: an import gives the copy
      // a new UUID, and its history must follow it.
      for (final historyEntry in other.history) {
        history.add(
            historyEntry.cloneInto(parent, toHistoryEntry: true, asUuid: uuid));
      }
    }
  }

  List<String> _diffMap(Map<Object, Object?> a, Map<Object, Object?> b) {
    final keys = {...a.keys, ...b.keys};
    final ret = <String>[];
    for (final key in keys) {
      if (a[key] != b[key]) {
        ret.add(key.toString());
      }
    }
    return ret;
  }
}

class KdbxEntry extends KdbxObject {
  /// Creates a new entry in the given parent group.
  /// callers are still responsible for calling [parent.addEntry(..)]!
  ///
  /// FIXME: this makes no sense, we should automatically attach this to the parent.
  KdbxEntry.create(
    KdbxFile file,
    KdbxGroup parent, {
    this.isHistoryEntry = false,
  })  : history = [],
        super.create(file.ctx, file, 'Entry', parent) {
    icon.set(KdbxIcon.Key);
    _browserSettings = BrowserEntrySettings.defaultFor(
        file.body.meta.browserSettings.defaultMatchAccuracy);
  }

  KdbxEntry.read(KdbxReadWriteContext ctx, KdbxGroup? parent, XmlElement node,
      {this.isHistoryEntry = false})
      : history = [],
        super.read(ctx, parent, node) {
    if (!_readFast(ctx, parent, node)) {
      _readGeneral(ctx, parent, node);
    }
  }

  /// Reads the strings, attachments and history of [node] in one pass over its children. Returns false, having read
  /// nothing, if the entry is not laid out as usual (for example a string without exactly one key), in which case
  /// [_readGeneral] reads it and reports any problem exactly as it always has.
  bool _readFast(KdbxReadWriteContext ctx, KdbxGroup? parent, XmlElement node) {
    final strings = <MapEntry<KdbxKey, StringValue?>>[];
    final binaryElements = <XmlElement>[];
    XmlElement? historyElement;
    var historyCount = 0;
    for (final child in node.children) {
      if (child is! XmlElement) {
        continue;
      }
      switch (child.name.qualified) {
        case KdbxXml.NODE_STRING:
          XmlElement? keyElement;
          XmlElement? valueElement;
          for (final part in child.children) {
            if (part is! XmlElement) {
              continue;
            }
            final partName = part.name.qualified;
            if (partName == KdbxXml.NODE_KEY) {
              if (keyElement != null) {
                return false;
              }
              keyElement = part;
            } else if (partName == KdbxXml.NODE_VALUE) {
              if (valueElement != null) {
                return false;
              }
              valueElement = part;
            }
          }
          if (keyElement == null || valueElement == null) {
            return false;
          }
          final key = KdbxKey(keyElement.textContent);
          if (valueElement
                  .attributeValue(KdbxXml.ATTR_PROTECTED)
                  ?.toLowerCase() ==
              'true') {
            strings.add(
                MapEntry(key, KdbxFile.protectedValueForNode(valueElement)));
          } else {
            strings.add(MapEntry(key, PlainValue(valueElement.textContent)));
          }
        case KdbxXml.NODE_BINARY:
          binaryElements.add(child);
        case KdbxXml.NODE_HISTORY:
          historyElement = child;
          historyCount++;
      }
    }
    _strings.addEntries(strings);
    // Attachments are rare, so they are read as they always have been
    _binaries.addEntries(binaryElements.map((el) => _readBinary(ctx, el)));
    // As with `findElements(History).singleOrNull`: more than one History element means no history
    if (historyCount == 1) {
      for (final child in historyElement!.children) {
        if (child is XmlElement && child.name.qualified == 'Entry') {
          history.add(KdbxEntry.read(ctx, parent, child, isHistoryEntry: true));
        }
      }
    }
    return true;
  }

  MapEntry<KdbxKey, KdbxBinary> _readBinary(
      KdbxReadWriteContext ctx, XmlElement el) {
    final key = KdbxKey(el.findElements(KdbxXml.NODE_KEY).single.text);
    final valueNode = el.findElements(KdbxXml.NODE_VALUE).single;
    final ref = valueNode.getAttribute(KdbxXml.ATTR_REF);
    if (ref != null) {
      final refId = int.parse(ref);
      final binary = ctx.binaryById(refId);
      if (binary == null) {
        throw KdbxCorruptedFileException(
            'Unable to find binary with id $refId');
      }
      return MapEntry(key, binary);
    }
    return MapEntry(key, KdbxBinary.readBinaryXml(valueNode, isInline: true));
  }

  void _readGeneral(
      KdbxReadWriteContext ctx, KdbxGroup? parent, XmlElement node) {
    _strings.addEntries(node.findElements(KdbxXml.NODE_STRING).map((el) {
      final key = KdbxKey(el.findElements(KdbxXml.NODE_KEY).single.text);
      final valueNode = el.findElements(KdbxXml.NODE_VALUE).single;
      if (valueNode.getAttribute(KdbxXml.ATTR_PROTECTED)?.toLowerCase() ==
          'true') {
        return MapEntry(key, KdbxFile.protectedValueForNode(valueNode));
      } else {
        return MapEntry(key, PlainValue(valueNode.text));
      }
    }));
    _binaries.addEntries(node
        .findElements(KdbxXml.NODE_BINARY)
        .map((el) => _readBinary(ctx, el)));
    history.addAll(node
            .findElements(KdbxXml.NODE_HISTORY)
            .singleOrNull
            ?.findElements('Entry')
            .map((entry) =>
                KdbxEntry.read(ctx, parent, entry, isHistoryEntry: true))
            .toList() ??
        []);
  }

  @override
  KdbxGroup get parent => super.parent!;

  List<String> get androidPackageNames {
    final tempJson = customData['KeeVault.AndroidPackageNames'];

    if (tempJson != null) {
      return (json.decode(tempJson) as List<dynamic>).cast<String>();
    }

    return [];
  }

  set androidPackageNames(List<String> names) {
    customData['KeeVault.AndroidPackageNames'] = json.encode(names);
  }

  static const _browserSettingsName = 'KPRPC JSON';
  static const _browserSettingsKey =
      KdbxKey._(_browserSettingsName, 'kprpc json');

  // The getter caches the parsed value. The cache is cleared when either
  // stored `KPRPC JSON` value changes. Changes to other values must not clear
  // it: callers may edit the cached object, change other fields and only then
  // use the setter to store their edits.
  BrowserEntrySettings? _browserSettings;
  BrowserEntrySettings get browserSettings {
    return _browserSettings ??= _readBrowserSettings();
  }

  /// Reads the entry's configuration from `KPRPC JSON` in the same order as
  /// KeePassRPC's `GetKPRPCConfigNormalised`: the v2 custom data if it can be
  /// read, otherwise the v1 string (converted to v2), otherwise the default
  /// configuration. A value that is not valid JSON, or has the wrong types,
  /// cannot be read. Nothing is written here, so the stored values stay as
  /// they are until the setter is used.
  BrowserEntrySettings _readBrowserSettings() {
    final minimumMatchAccuracy =
        file!.body.meta.browserSettings.defaultMatchAccuracy;
    final cdJson = getCustomData('KPRPC JSON');
    if (cdJson != null) {
      try {
        return BrowserEntrySettings.fromJson(cdJson,
            minimumMatchAccuracy: minimumMatchAccuracy);
      } on Object {
        // The message is not logged: it would contain part of the stored value.
        _logger.warning(
            'KPRPC JSON custom data on an entry is not valid. The KPRPC JSON string is used if it can be read, otherwise the default configuration.');
      }
    }
    final stringJson = stringEntries
        .firstWhereOrNull((s) => s.key.key == 'KPRPC JSON')
        ?.value
        ?.getText();
    if (stringJson != null) {
      try {
        return BrowserEntrySettingsV1.fromJson(stringJson,
                minimumMatchAccuracy: minimumMatchAccuracy)
            .convertToV2(GuidService());
      } on Object {
        _logger.warning(
            'KPRPC JSON string on an entry is not valid and the default configuration is used.');
      }
    }
    return BrowserEntrySettings.defaultFor(minimumMatchAccuracy);
  }

  set browserSettings(BrowserEntrySettings settings) {
    setCustomData('KPRPC JSON', settings.toJson());
    try {
      final v1 = settings.convertToV1();
      setString(KdbxKey('KPRPC JSON'), ProtectedValue.fromString(v1.toJson()));
    } catch (ex) {
      _logger.severe(
          'String KPRPC JSON failed to convert or write. This may indicate a newer version of Kee Vault was used to create this configuration.');
    }
    _browserSettings = null;
  }

  /// Stores [settings] like the [browserSettings] setter, but for automatic
  /// data repairs (for example when an entry's stored configuration is known
  /// to be broken), not for a user's edit.
  ///
  /// Unlike an edit, a repair:
  /// * sets the entry's last modification time to its original value plus one
  ///   second (or to now, if it has none). The repaired copy is then newer than
  ///   the unrepaired one, so it wins KDBX merges in old clients and KeePass.
  ///   The time is not "now" because every copy of a vault that the app reads
  ///   gets repaired, at different moments: "now" would make the same repair
  ///   produce different times, and a merge would see a change on every
  ///   device. Original plus one second gives the same content and the same
  ///   time wherever the repair runs. KDBX stores times to the second, so the
  ///   original is truncated to whole seconds before adding the second;
  /// * adds no history entry, because nobody changed the entry and the history
  ///   should show only what the user did;
  /// * leaves the file clean if it was clean before (the repair is not a change
  ///   the user needs to save), and leaves it dirty if it was already dirty.
  void repairBrowserSettings(BrowserEntrySettings settings) {
    final v2Json = settings.toJson();
    String? v1Json;
    try {
      v1Json = settings.convertToV1().toJson();
    } catch (ex) {
      _logger.severe(
          'String KPRPC JSON failed to convert for a repair. Only the custom data is repaired.');
    }
    final entryWasDirty = isDirty;
    final listedAsDirty = file?.dirtyObjects.contains(this) ?? false;
    final originalModified = times.lastModificationTime.get();
    final repairedModified = originalModified == null
        ? clock.now().toUtc()
        : DateTime.fromMillisecondsSinceEpoch(
                originalModified.millisecondsSinceEpoch ~/ 1000 * 1000,
                isUtc: true)
            .add(const Duration(seconds: 1));
    _repairingBrowserSettings = true;
    try {
      modify(() {
        customData[_browserSettingsName] = v2Json;
        if (v1Json != null) {
          _strings[KdbxKey(_browserSettingsName)] =
              ProtectedValue.fromString(v1Json);
        }
        times.lastModificationTime.set(repairedModified);
      }, preserveModificationTime: true);
    } finally {
      _repairingBrowserSettings = false;
    }
    _browserSettings = null;
    if (!entryWasDirty) {
      clean();
      if (!listedAsDirty) {
        file?.cleanObject(this);
      }
    }
  }

  /// Set while [repairBrowserSettings] runs, so [onBeforeFirstModify] adds no
  /// history entry.
  bool _repairingBrowserSettings = false;

  final bool isHistoryEntry;

  final List<KdbxEntry> history;

  ColorNode get foregroundColor =>
      ColorNode(this, KdbxXml.NODE_FOREGROUND_COLOR);
  ColorNode get backgroundColor =>
      ColorNode(this, KdbxXml.NODE_BACKGROUND_COLOR);
  StringNode get overrideURL => StringNode(this, KdbxXml.NODE_OVERRIDE_URL);
  NullableBooleanNode get qualityCheck =>
      NullableBooleanNode(this, KdbxXml.NODE_QUALITY_CHECK);

  @override
  set file(KdbxFile? file) {
    super.file = file;
    // TODO this looks like some weird workaround, get rid of the
    // `file` reference.
    for (final historyEntry in history) {
      historyEntry.file = file;
    }
  }

  void addAutofillUrl(String webDomain, String? scheme) {
    final newUrl = '${scheme ?? "http"}://$webDomain';
    final currentUrl = stringEntries
        .firstWhereOrNull((s) => s.key == KdbxKeyCommon.URL)
        ?.value
        ?.getText();
    final alreadyPresent =
        newUrl == currentUrl || browserSettings.includeUrls.contains(newUrl);
    if (!alreadyPresent) {
      if (currentUrl == null) {
        setString(KdbxKeyCommon.URL, PlainValue(newUrl));
      } else {
        browserSettings.includeUrls.add(newUrl);
      }
    }
    browserSettings.matcherConfigs
        .removeWhere((mc) => mc.matcherType == EntryMatcherType.Hide);
    browserSettings = browserSettings;
    return;
  }

  void addAndroidPackageName(String name) {
    if (!androidPackageNames.contains(name)) {
      final updatedList = androidPackageNames..add(name);
      androidPackageNames = updatedList;
    }
    browserSettings.matcherConfigs
        .removeWhere((mc) => mc.matcherType == EntryMatcherType.Hide);
    browserSettings = browserSettings;
    return;
  }

  @override
  void onBeforeFirstModify() {
    super.onBeforeFirstModify();
    if (_repairingBrowserSettings) {
      return;
    }
    history.add(KdbxEntry.read(
      ctx,
      parent,
      toXml(),
      isHistoryEntry: true,
    )..file = file);
  }

  @override
  Set<String> get xmlChildrenBuiltOnSave => const {
        'Times',
        KdbxXml.NODE_CUSTOM_DATA,
        KdbxXml.NODE_STRING,
        KdbxXml.NODE_HISTORY,
        KdbxXml.NODE_BINARY,
      };

  @override
  XmlElement toXml() {
    final el = super.toXml()..replaceSingle(customData.toXml());

    if (ctx.version < KdbxVersion.V4_1) {
      XmlUtils.removeChildrenByName(el, KdbxXml.NODE_QUALITY_CHECK);
      XmlUtils.removeChildrenByName(el, KdbxXml.NODE_PREVIOUS_PARENT_GROUP);
    }

    XmlUtils.removeChildrenByName(el, KdbxXml.NODE_STRING);
    XmlUtils.removeChildrenByName(el, KdbxXml.NODE_HISTORY);
    XmlUtils.removeChildrenByName(el, KdbxXml.NODE_BINARY);
    el.children.addAll(stringEntries.map((stringEntry) {
      final value = XmlElement(XmlName(KdbxXml.NODE_VALUE));
      if (stringEntry.value is ProtectedValue) {
        value.attributes.add(
            XmlAttribute(XmlName(KdbxXml.ATTR_PROTECTED), KdbxXml.VALUE_TRUE));
        KdbxFile.setProtectedValueForNode(
            value, stringEntry.value as ProtectedValue);
      } else if (stringEntry.value is StringValue) {
        value.children.add(XmlText(stringEntry.value!.getText()));
      }
      return XmlElement(XmlName(KdbxXml.NODE_STRING))
        ..children.addAll([
          XmlElement(XmlName(KdbxXml.NODE_KEY))
            ..children.add(XmlText(stringEntry.key.key)),
          value,
        ]);
    }));
    el.children.addAll(binaryEntries.map((binaryEntry) {
      final key = binaryEntry.key;
      final binary = binaryEntry.value;
      final value = XmlElement(XmlName(KdbxXml.NODE_VALUE));
      if (binary.isInline) {
        binary.saveToXml(value);
      } else {
        final binaryIndex = ctx.findBinaryId(binary);
        value.addAttribute(KdbxXml.ATTR_REF, binaryIndex.toString());
      }
      return XmlElement(XmlName(KdbxXml.NODE_BINARY))
        ..children.addAll([
          XmlElement(XmlName(KdbxXml.NODE_KEY))..children.add(XmlText(key.key)),
          value,
        ]);
    }));
    if (!isHistoryEntry) {
      el.children.add(
        XmlElement(XmlName(KdbxXml.NODE_HISTORY))
          ..children.addAll(history.map(_historyItemXml)),
      );
    }
    return el;
  }

  /// The XML of [historyEntry], with this entry's UUID. A history item must
  /// have the UUID of its entry: KeePass and Kee Vault 1 (kdbxweb) give the
  /// entry the history item's UUID when it is restored. Older versions of this
  /// library and of Kee Vault gave imported entries a new UUID but left their
  /// history with the old one (or gave each history item a random one), so
  /// files written then are corrected whenever they are next saved.
  XmlElement _historyItemXml(KdbxEntry historyEntry) {
    final el = historyEntry.toXml();
    if (historyEntry.uuid != uuid) {
      el.findElements(KdbxXml.NODE_UUID).first
        ..children.clear()
        ..children.add(XmlText(uuid.uuid));
    }
    return el;
  }

  /// Fixed number of bytes added to the size of every entry (see
  /// [approximateSizeInBytes]). Same value as KeePass 2.59.
  static const sizeOverheadBytes = 276;

  /// Approximate in-memory size of this entry in bytes, used to enforce the
  /// maximum history size (see [KdbxMeta.historyMaxSize]). Implements KeePass
  /// 2.59 `PwEntry.GetSize()`, which assumes 64-bit references and 2 bytes per
  /// UTF-16 code unit. It counts strings, attachments, auto-type, history,
  /// the override URL, tags and custom data. Does not modify any values.
  int get approximateSizeInBytes {
    var bytes = sizeOverheadBytes;
    var chars = 0;

    bytes += _strings.length * 40;
    for (final entry in _strings.entries) {
      chars += entry.key.key.length + (entry.value?.getText().length ?? 0);
    }

    bytes += _binaries.length * 65;
    for (final entry in _binaries.entries) {
      chars += entry.key.key.length;
      bytes += entry.value.value.length;
    }

    // Auto-type is not modelled by this class. It is kept in the XML node.
    final autoType = node.findElements('AutoType').firstOrNull;
    if (autoType != null) {
      chars += _childTextLength(autoType, 'DefaultSequence');
      final associations = autoType.findElements('Association');
      for (final association in associations) {
        bytes += 24;
        chars += _childTextLength(association, 'Window') +
            _childTextLength(association, 'KeystrokeSequence');
      }
    }

    bytes += history.length * 8;
    for (final historyEntry in history) {
      bytes += historyEntry.approximateSizeInBytes;
    }

    chars += overrideURL.get()?.length ?? 0;

    // Parsed as KeePass 2.59 does, which differs from [tags]: only `,` and `;`
    // separate tags, each is trimmed and empty ones are ignored.
    final rawTags =
        node.findElements(KdbxXml.NODE_TAGS).firstOrNull?.innerText ?? '';
    final entryTags = rawTags
        .split(RegExp('[,;]'))
        .map((tag) => tag.trim())
        .where((tag) => tag.isNotEmpty);
    for (final tag in entryTags) {
      bytes += 8;
      chars += tag.length;
    }

    for (final item in customData.entries) {
      bytes += 16;
      chars += item.key.length + item.value.length;
    }

    return bytes + chars * 2;
  }

  static int _childTextLength(XmlElement parent, String name) =>
      parent.findElements(name).firstOrNull?.innerText.length ?? 0;

  final Map<KdbxKey, StringValue?> _strings = {};

  final Map<KdbxKey, KdbxBinary> _binaries = {};

  Iterable<MapEntry<KdbxKey, KdbxBinary>> get binaryEntries =>
      _binaries.entries;

  KdbxBinary? getBinary(KdbxKey key) => _binaries[key];

//  Map<KdbxKey, StringValue> get strings => UnmodifiableMapView(_strings);

  Iterable<MapEntry<KdbxKey, StringValue?>> get stringEntries =>
      _strings.entries;

  StringValue? getString(KdbxKey key) => _strings[key];

  void setString(KdbxKey key, StringValue? value) {
    if (_strings[key] == value) {
      _logger.finest('Value did not change for $key');
      return;
    }
    modify(() {
      if (value == null) {
        _strings.remove(key);
      } else {
        _strings[key] = value;
      }
      _onStringChanged(key);
    });
  }

  void renameKey(KdbxKey oldKey, KdbxKey newKey) {
    final value = _strings[oldKey];
    removeString(oldKey);
    _strings[newKey] = value;
    _onStringChanged(newKey);
  }

  void _onStringChanged(KdbxKey key) {
    if (key == _browserSettingsKey) {
      _browserSettings = null;
    }
  }

  @override
  void setCustomData(String key, String? value) {
    final changed = getCustomData(key) != value;
    super.setCustomData(key, value);
    if (changed && key == _browserSettingsName) {
      _browserSettings = null;
    }
  }

  void removeString(KdbxKey key) => setString(key, null);

  String? _plainValue(KdbxKey key) {
    final value = _strings[key];
    if (value is PlainValue) {
      return value.getText();
    }
    return value?.toString();
  }

  String get label =>
      _plainValue(KdbxKeyCommon.TITLE)?.takeUnlessBlank() ??
      _plainValue(KdbxKeyCommon.URL)?.takeUnlessBlank() ??
      '';

  set label(String label) => setString(KdbxKeyCommon.TITLE, PlainValue(label));

  /// Creates a new binary and adds it to this entry.
  KdbxBinary createBinary({
    required bool isProtected,
    required String name,
    required Uint8List bytes,
  }) {
    // make sure we don't have a path, just the file name.
    final key = _uniqueBinaryName(path.basename(name));
    final binary = KdbxBinary(
      isInline: false,
      isProtected: isProtected,
      value: bytes,
    );
    modify(() {
      file!.ctx.addBinary(binary);
      _binaries[key] = binary;
    });
    return binary;
  }

  void removeBinary(KdbxKey binaryKey) {
    modify(() {
      final binary = _binaries.remove(binaryKey);
      if (binary == null) {
        throw StateError(
            'Trying to remove binary key $binaryKey does not exist.');
      }
      // binary will not be removed (yet) from file, because it will
      // be referenced in history.
    });
  }

  KdbxKey _uniqueBinaryName(String fileName) {
    final lastIndex = fileName.lastIndexOf('.');
    final baseName =
        lastIndex > -1 ? fileName.substring(0, lastIndex) : fileName;
    final ext = lastIndex > -1 ? fileName.substring(lastIndex + 1) : 'ext';
    for (var i = 0; i < 1000; i++) {
      final k = i == 0 ? KdbxKey(fileName) : KdbxKey('$baseName$i.$ext');
      if (!_binaries.containsKey(k)) {
        return k;
      }
    }
    throw StateError('Unable to find unique name for $fileName');
  }

  static KdbxEntry? _findHistoryEntry(
          List<KdbxEntry> history, DateTime? lastModificationTime) =>
      history.firstWhereOrNull((history) =>
          history.times.lastModificationTime.get() == lastModificationTime);

  @override
  void import(KdbxEntry other, Map<KdbxUuid, KdbxUuid> uuidMap) {
    return;
    //_overwriteFrom(OverwriteContext.noop, other, includeHistory: true);
  }

  @override
  void merge(MergeContext mergeContext, KdbxEntry other) {
    assertSameUuid(other, 'merge');
    if (other.wasModifiedAfter(this)) {
      _logger.finest('$this has incoming changes.');
      // other object is newer, create new history entry and copy fields.
      modify(() => _overwriteFrom(mergeContext, other),
          preserveModificationTime: true);
    } else if (wasModifiedAfter(other)) {
      _logger.finest('$this has outgoing changes.');
      // we are newer. check if the old revision lives on in our history.
      final theirLastModificationTime = other.times.lastModificationTime.get();
      final historyEntry =
          _findHistoryEntry(history, theirLastModificationTime);
      if (historyEntry == null) {
        // it seems like we don't know about that state, so we have to add
        // it to history.
        history.add(other.cloneInto(parent, toHistoryEntry: true));
      }
    } else {
      _logger.finest('$this has no changes.');
    }

    mergeEntryHistory(mergeContext, history, other.history);

    mergeContext.markAsMerged(this);
  }

  void mergeEntryHistory(MergeContext mergeContext, List<KdbxEntry> history,
      List<KdbxEntry> otherHistory) {
    final dict = SplayTreeMap<DateTime?, KdbxEntry>();

    for (final historyEntry in history) {
      dict[historyEntry.times.lastModificationTime.get()] = historyEntry;
    }

    for (final historyEntry in otherHistory) {
      final key = historyEntry.times.lastModificationTime.get();
      if (!dict.containsKey(key)) {
        dict[key] =
            historyEntry.cloneInto(parent, toHistoryEntry: true, asUuid: uuid);
        mergeContext.trackChange(
          this,
          debug: 'merge in history '
              '$key',
        );
      }
    }

    history.clear();
    history.addAll(dict.values);
  }

  String debugLabel() =>
      label.takeUnlessBlank() ?? _plainValue(KdbxKeyCommon.USER_NAME) ?? '';

  @override
  String toString() {
    return 'KdbxEntry{uuid=$uuid}';
  }

  void revertToHistoryEntry(int index) {
    final requestedHistoryItem = history[index];
    modify(() => _overwriteFrom(OverwriteContext.noop, requestedHistoryItem));
  }
}
