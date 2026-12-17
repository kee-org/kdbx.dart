import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:argon2_ffi_base/argon2_ffi_base.dart';
import 'package:clock/clock.dart';
import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:kdbx/kdbx.dart';
import 'package:kdbx/src/crypto/key_encrypter_kdf.dart';
import 'package:kdbx/src/crypto/protected_salt_generator.dart';
import 'package:kdbx/src/internal/crypto_utils.dart';
import 'package:kdbx/src/internal/extension_utils.dart';
import 'package:kdbx/src/internal/pointycastle_argon2.dart';
import 'package:kdbx/src/kdbx_deleted_object.dart';
import 'package:kdbx/src/kdbx_entry.dart';
import 'package:kdbx/src/kdbx_header.dart';
import 'package:kdbx/src/kdbx_object.dart';
import 'package:kdbx/src/kdbx_xml.dart';
import 'package:kdbx/src/utils/byte_utils.dart';
import 'package:kdbx/src/utils/gzip.dart';
import 'package:kdbx/src/utils/xml_parser.dart';
import 'package:kdbx/src/utils/xml_writer.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:pointycastle/export.dart';
import 'package:xml/xml.dart';
import 'package:xml/xml.dart' as xml;

final _logger = Logger('kdbx.format');

/// Context used during reading and writing.
class KdbxReadWriteContext {
  KdbxReadWriteContext({
    required this.header,
  })  : _binaries = [],
        _deletedObjects = [];

  static final kdbxContext = Expando<KdbxReadWriteContext>();

  static KdbxReadWriteContext kdbxContextForNode(xml.XmlNode node) {
    final ret = kdbxContext[node.document!];
    if (ret == null) {
      throw StateError('Unable to locate kdbx context for document.');
    }
    return ret;
  }

  static void setKdbxContextForNode(
      xml.XmlNode node, KdbxReadWriteContext ctx) {
    kdbxContext[node.document!] = ctx;
  }

  @protected
  final List<KdbxBinary> _binaries;
  final List<KdbxDeletedObject> _deletedObjects;

  Iterable<KdbxBinary> get binariesIterable => _binaries;

  final KdbxHeader header;

  int get versionMajor => header.version.major;
  KdbxVersion get version => header.version;

  void initContext(Iterable<KdbxBinary> binaries,
      Iterable<KdbxDeletedObject> deletedObjects) {
    _binaries.addAll(binaries);
    _deletedObjects.addAll(deletedObjects);
  }

  KdbxBinary? binaryById(int id) {
    if (id >= _binaries.length) {
      return null;
    }
    return _binaries[id];
  }

  void addBinary(KdbxBinary binary) {
    _binaries.add(binary);
  }

  KdbxBinary? findBinaryByValue(KdbxBinary binary) {
    // TODO create a hashset or map?
    return _binaries.firstWhereOrNull((element) => element.valueEqual(binary));
  }

  /// finds the ID of the given binary.
  /// if it can't be found, [KdbxCorruptedFileException] is thrown.
  int findBinaryId(KdbxBinary binary) {
    assert(!binary.isInline);
    final id = _binaries.indexOf(binary);
    if (id < 0) {
      throw KdbxCorruptedFileException('Unable to find binary.'
          ' (${binary.value.length},${binary.isInline})');
    }
    return id;
  }

  /// removes the given binary. Does not check if it is still referenced
  /// in any [KdbxEntry]!!
  void removeBinary(KdbxBinary binary) {
    if (!_binaries.remove(binary)) {
      throw KdbxCorruptedFileException(
          'Tried to remove binary which is not in this file.');
    }
  }

  void removeUnusedBinaries(Set<int> usedIndexes) {
    final unusedIndexes = <int>[];
    _binaries.forEachIndexed((index, element) {
      if (!usedIndexes.contains(index)) {
        unusedIndexes.add(index);
      }
    });
    // ignore: prefer_foreach
    for (final index in unusedIndexes.reversed) {
      _binaries.removeAt(index);
    }
  }

  void recordObjectDeletion(KdbxObject kdbxObject) {
    _deletedObjects.add(KdbxDeletedObject.create(this, kdbxObject.uuid));
  }
}

class KdbxBody extends KdbxNode {
  KdbxBody.create(this.meta, this.rootGroup) : super.create('KeePassFile') {
    node.children.add(meta.node);
    final rootNode = xml.XmlElement(xml.XmlName('Root'));
    node.children.add(rootNode);
    rootNode.children.add(rootGroup.node);
  }

  KdbxBody.read(
    super.node,
    this.meta,
    this.rootGroup,
  ) : super.read();

//  final xml.XmlDocument xmlDocument;
  final KdbxMeta meta;
  final KdbxGroup rootGroup;

  @visibleForTesting
  List<KdbxDeletedObject> get deletedObjects => ctx._deletedObjects;

  /// How a save's time is divided between its stages, roughly as it is spent: building each entry's XML, protecting the
  /// protected values, writing the XML text, then compressing and encrypting it
  static const _saveBuildEnd = 0.40;
  static const _saveProtectEnd = 0.47;
  static const _saveWriteEnd = 0.70;

  /// The XML of the file, as UTF-8 bytes, built and written in slices of work between which [progress] pauses
  Future<Uint8List> _xmlBytes(KdbxFile kdbxFile,
      ProtectedSaltGenerator saltGenerator, KdbxProgress progress) async {
    kdbxFile.beginSave();
    final xml = await generateXmlAsync(
      saltGenerator,
      progress.stage(0.03, _saveBuildEnd),
      progress.stage(_saveBuildEnd, _saveProtectEnd),
    );
    return writeXmlBytes(xml, progress.stage(_saveProtectEnd, _saveWriteEnd));
  }

  Future<void> writeV3(WriterHelper writer, KdbxFile kdbxFile,
      ProtectedSaltGenerator saltGenerator,
      [KdbxProgress? progress]) async {
    progress ??= KdbxProgress.none();
    final xmlBytes = await _xmlBytes(kdbxFile, saltGenerator, progress);
    final compressedBytes = (kdbxFile.header.compression == Compression.gzip
        ? await gzipEncodeAsync(xmlBytes)
        : xmlBytes);

    final encrypted = await _encryptV3(kdbxFile, compressedBytes);
    writer.writeBytes(encrypted);
  }

  Future<void> writeV4(WriterHelper writer, KdbxFile kdbxFile,
      ProtectedSaltGenerator saltGenerator, KeysV4 keys,
      [KdbxProgress? progress]) async {
    progress ??= KdbxProgress.none();
    final bodyWriter = WriterHelper();
    final xmlBytes = await _xmlBytes(kdbxFile, saltGenerator, progress);
    kdbxFile.header.innerHeader.updateBinaries(kdbxFile.ctx.binariesIterable);
    kdbxFile.header.writeInnerHeader(bodyWriter);
    bodyWriter.writeBytes(xmlBytes);
    final transformed = await kdbxFile.kdbxFormat.bodyTransformer.encode(
      bodyWriter.output.takeBytes(),
      KdbxFormat._bodyParams(kdbxFile.header, keys),
    );
    writer.writeBytes(transformed);
  }

  Future<Uint8List> _encryptV3(
      KdbxFile kdbxFile, Uint8List compressedBytes) async {
    final byteWriter = WriterHelper();
    byteWriter.writeBytes(
        kdbxFile.header.fields[HeaderFields.StreamStartBytes]!.bytes);
    HashedBlockReader.writeBlocks(ReaderHelper(compressedBytes), byteWriter);
    final bytes = byteWriter.output.toBytes();

    final masterKey = await KdbxFormat._generateMasterKeyV3(
        kdbxFile.header, kdbxFile.credentials);
    final encrypted = KdbxFormat._encryptDataAes(masterKey, bytes,
        kdbxFile.header.fields[HeaderFields.EncryptionIV]!.bytes);
    return encrypted;
  }

  KdbxReadWriteContext get ctx => rootGroup.ctx;

  Map<KdbxUuid, KdbxObject> _createObjectIndex() => Map.fromEntries({
        ...rootGroup.getAllGroups(),
        ...rootGroup.getAllEntries()
      }.map((k, e) => MapEntry(e.uuid, e)).entries);

  MergeContext merge(KdbxBody other) {
    final (mergeContext, incomingDeleted) = _startMerge(other);
    rootGroup.merge(mergeContext, other.rootGroup);
    _finishMerge(other, mergeContext, incomingDeleted);
    return mergeContext;
  }

  /// [merge] in slices of work, between which [stage] pauses (one entry at a time). The result is the same.
  Future<MergeContext> mergeInSlices(
      KdbxBody other, KdbxProgressStage stage) async {
    stage.begin();
    final (mergeContext, incomingDeleted) = _startMerge(other);
    await rootGroup.mergeInSlices(mergeContext, other.rootGroup,
        KdbxEntrySlices(stage, other.rootGroup.getAllEntries().length));
    _finishMerge(other, mergeContext, incomingDeleted);
    stage.end();
    return mergeContext;
  }

  (MergeContext, Map<KdbxUuid, KdbxDeletedObject>) _startMerge(KdbxBody other) {
    // sync deleted objects.
    final deleted =
        Map.fromEntries(ctx._deletedObjects.map((e) => MapEntry(e.uuid, e)));
    final incomingDeleted = <KdbxUuid, KdbxDeletedObject>{};

    for (final obj in other.ctx._deletedObjects) {
      if (!deleted.containsKey(obj.uuid)) {
        final del = KdbxDeletedObject.create(ctx, obj.uuid,
            deletionTime: obj.deletionTime.get());
        ctx._deletedObjects.add(del);
        incomingDeleted[del.uuid] = del;
        deleted[del.uuid] = del;
      }
    }

    final mergeContext = MergeContext(
      objectIndex: _createObjectIndex(),
      deletedObjects: deleted,
    );

    // sync binaries
    for (final binary in other.ctx.binariesIterable) {
      if (ctx.findBinaryByValue(binary) == null) {
        ctx.addBinary(binary);
        mergeContext.trackChange(this,
            debug: 'adding new binary ${binary.value.length}');
      }
    }
    meta.merge(other.meta, mergeContext);
    return (mergeContext, incomingDeleted);
  }

  void _finishMerge(KdbxBody other, MergeContext mergeContext,
      Map<KdbxUuid, KdbxDeletedObject> incomingDeleted) {
    // remove deleted objects
    for (final incomingDelete in incomingDeleted.values) {
      final object = mergeContext.objectIndex[incomingDelete.uuid];
      if (object == null) {
        mergeContext.trackWarning(
            '${incomingDelete.uuid} was not found in current object index so could not be deleted. Probably this is because the object was created and deleted before this KDBX file ever saw it.');
        continue;
      }
      if (object.parent == null) {
        mergeContext.trackWarning('Unable to delete object $object - '
            'already deleted? (${incomingDelete.uuid})');
        continue;
      }
      object.file!.delete(object, alreadyTracked: true);
      mergeContext.trackChange(object, debug: 'deleted');
    }

    _restoreUsedCustomIcons(other.meta, mergeContext);
    cleanup();

    // Built only when logged: describing every change of a large merge takes a while
    _logger.info(() => 'Finished merging:\n${mergeContext.debugChanges()}');
    _logger.info(() => 'Merged: ${mergeContext.merged} vs. '
        '(local objects: ${mergeContext.objectIndex.length}, '
        'incoming objects: ${other._createObjectIndex().length})');

    // sanity checks
    if (mergeContext.merged.keys.length != mergeContext.objectIndex.length) {
      //throw Exception('WTF merge failure');
      // TODO figure out what went wrong.
    }
  }

  /// Copies from [otherMeta] the custom icons that are used here but missing.
  ///
  /// [KdbxMeta.merge] leaves out an icon that has been deleted, but whether it
  /// is still needed is only known once the objects have been merged: an icon
  /// that was unused in one copy of the file can be in use in another.
  void _restoreUsedCustomIcons(KdbxMeta otherMeta, MergeContext mergeContext) {
    void restoreFor(KdbxObject object) {
      final uuid = object.customIconUuid.get();
      if (uuid == null || meta.customIcons.containsKey(uuid)) {
        return;
      }
      final icon = otherMeta.customIcons[uuid];
      if (icon == null) {
        return;
      }
      meta.addCustomIcon(icon);
      mergeContext.trackChange(meta, debug: 'restored custom icon $uuid');
    }

    for (final entry in rootGroup.getAllEntries().values) {
      restoreFor(entry);
      entry.history.forEach(restoreFor);
    }
    rootGroup.getAllGroups().values.forEach(restoreFor);
  }

  KdbxGroup import(KdbxBody other, {String? groupName}) {
    final (destGroup, importedUuidMap) = _startImport(other, groupName);
    destGroup.import(other.rootGroup, importedUuidMap);
    _finishImport(other, destGroup, importedUuidMap);
    return destGroup;
  }

  /// [import] in slices of work, between which [stage] pauses (one entry at a time). The result is the same.
  Future<KdbxGroup> importInSlices(KdbxBody other, KdbxProgressStage stage,
      {String? groupName}) async {
    stage.begin();
    final (destGroup, importedUuidMap) = _startImport(other, groupName);
    await destGroup.importInSlices(other.rootGroup, importedUuidMap,
        KdbxEntrySlices(stage, other.rootGroup.getAllEntries().length));
    _finishImport(other, destGroup, importedUuidMap);
    stage.end();
    return destGroup;
  }

  (KdbxGroup, Map<KdbxUuid, KdbxUuid>) _startImport(
      KdbxBody other, String? groupName) {
    // deleted objects from other are now cleared since no merge against them can happen

    // import binaries
    for (final binary in other.ctx.binariesIterable) {
      if (ctx.findBinaryByValue(binary) == null) {
        ctx.addBinary(binary);
      }
    }
    meta.import(other.meta);

    final importedUuidMap = <KdbxUuid, KdbxUuid>{};
    final destGroup = KdbxGroup.create(
        ctx: ctx,
        parent: rootGroup,
        name: groupName ?? 'Imported at ${clock.now()}');
    rootGroup.addGroup(destGroup);
    return (destGroup, importedUuidMap);
  }

  void _finishImport(KdbxBody other, KdbxGroup destGroup,
      Map<KdbxUuid, KdbxUuid> importedUuidMap) {
    if ((other.meta.recycleBinEnabled.get() ?? false) &&
        other.meta.recycleBinUUID.get() != null) {
      final binUuid = importedUuidMap[other.meta.recycleBinUUID.get()];
      if (binUuid != null) {
        final importedBin = destGroup.getAllGroups().findByUuid(binUuid);
        importedBin?.name.set('Imported bin');
      }
    }
    cleanup();

    _logger.info('Finished importing');
  }

  void cleanup() {
    final now = clock.now().toUtc();
    final historyMaxItems = (meta.historyMaxItems.get() ?? 0) > 0
        ? meta.historyMaxItems.get()
        : (double.maxFinite).toInt();

    final historyMaxSize = meta.historyMaxSize.get();

    final usedCustomIcons = HashSet<KdbxUuid>();
    final unusedCustomIcons = HashSet<KdbxUuid>();
    final usedBinaries = <int>{};

    void trackEntryForCleanup(KdbxEntry e) {
      e.binaryEntries.toList().forEach((b) {
        final id = ctx.findBinaryId(b.value);
        usedBinaries.add(id);
      });
      if (e.customIcon != null) {
        usedCustomIcons.add(e.customIcon!.uuid);
      }
    }

    rootGroup.getAllEntries().values.forEach((e) {
      if (e.history.length > historyMaxItems!) {
        e.history.removeRange(0, e.history.length - historyMaxItems);
      }
      if (historyMaxSize != null && historyMaxSize >= 0) {
        _trimHistoryToSize(e, historyMaxSize);
      }
      trackEntryForCleanup(e);
      e.history.toList().forEach((he) {
        trackEntryForCleanup(he);
      });
    });
    rootGroup.getAllGroups().values.forEach((g) {
      if (g.customIcon != null) {
        usedCustomIcons.add(g.customIcon!.uuid);
      }
    });

    meta.customIcons.forEach((key, value) {
      if (!usedCustomIcons.contains(key)) {
        ctx._deletedObjects
            .add(KdbxDeletedObject.create(ctx, key, deletionTime: now));
        unusedCustomIcons.add(key);
      }
    });

    unusedCustomIcons.forEach(meta.removeCustomIcon);

    ctx.removeUnusedBinaries(usedBinaries);
  }

  /// Removes the oldest history items of [entry] until the total size of its
  /// history is at most [maxSize] bytes (as KeePass `PwEntry.MaintainBackups`).
  /// The most recent history item is never removed by this rule, even if it is
  /// larger than [maxSize] on its own: it is removed by a later cleanup once a
  /// newer history item exists.
  void _trimHistoryToSize(KdbxEntry entry, int maxSize) {
    final history = entry.history;
    if (history.length < 2) {
      return;
    }
    var total = 0;
    for (final item in history) {
      total += item.approximateSizeInBytes;
    }
    var remove = 0;
    // Never consider the last (most recent) item for removal.
    while (total > maxSize && remove < history.length - 1) {
      total -= history[remove].approximateSizeInBytes;
      remove++;
    }
    if (remove > 0) {
      history.removeRange(0, remove);
    }
  }

  xml.XmlDocument generateXml(ProtectedSaltGenerator saltGenerator) {
    final rootGroupNode = rootGroup.toXml();
    // update protected values...
    for (final el in rootGroupNode.findAllElements(KdbxXml.NODE_VALUE).where(
        (el) =>
            el.getAttribute(KdbxXml.ATTR_PROTECTED)?.toLowerCase() == 'true')) {
      _protectValue(el, saltGenerator);
    }
    return _document(rootGroupNode);
  }

  /// [generateXml] in slices of work, between which [build] and [protect] pause: building the XML of each entry, then
  /// protecting the protected values in document order. The result is the same.
  ///
  /// The groups are written as they are once every entry has been built, so an entry added during a pause is built
  /// then, and one removed is left out: the document is always one consistent state of the vault. An entry changed
  /// during a pause after it was built is saved as it was before, and stays dirty (see [KdbxFormat.save]).
  Future<xml.XmlDocument> generateXmlAsync(
    ProtectedSaltGenerator saltGenerator,
    KdbxProgressStage build,
    KdbxProgressStage protect,
  ) async {
    build.begin();
    final entries = rootGroup.getAllEntries().values.toList();
    final built = Map<KdbxEntry, xml.XmlElement>.identity();
    for (var i = 0; i < entries.length; i++) {
      built[entries[i]] = entries[i].toXml();
      if (build.due) {
        await build.pause(i + 1, entries.length);
      }
    }
    final rootGroupNode = rootGroup.toXmlUsing(built);
    build.end();

    // The parts of the document that can hold protected values, in document order: each child of a group that is not
    // itself a group (entries, mostly)
    protect.begin();
    final parts = <xml.XmlElement>[];
    void collect(xml.XmlElement group) {
      for (final child in group.children) {
        if (child is xml.XmlElement) {
          if (child.name.qualified == KdbxXml.NODE_GROUP) {
            collect(child);
          } else {
            parts.add(child);
          }
        }
      }
    }

    collect(rootGroupNode);
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      void protectIfProtected(xml.XmlElement el) {
        if (el.getAttribute(KdbxXml.ATTR_PROTECTED)?.toLowerCase() == 'true') {
          _protectValue(el, saltGenerator);
        }
      }

      if (part.name.qualified == KdbxXml.NODE_VALUE) {
        protectIfProtected(part);
      }
      XmlUtils.forEachDescendantElement(
          part, KdbxXml.NODE_VALUE, protectIfProtected);
      if (protect.due) {
        await protect.pause(i + 1, parts.length);
      }
    }
    protect.end();
    return _document(rootGroupNode);
  }

  void _protectValue(xml.XmlElement el, ProtectedSaltGenerator saltGenerator) {
    final pv = KdbxFile.protectedValues[el];
    if (pv != null) {
      final newValue = saltGenerator.encryptToBase64(pv.getText());
      el.children.clear();
      el.children.add(xml.XmlText(newValue));
    } else {
      // this is always an error, not just during debug.
      throw StateError('Unable to find protected value for $el ${el.parent}');
    }
  }

  xml.XmlDocument _document(xml.XmlElement rootGroupNode) {
    // Built directly rather than with an XmlBuilder, which would copy the whole tree of entries once more
    final metaNode = meta.toXml();
    final deletedObjectsNode = XmlUtils.createNode(
      KdbxXml.NODE_DELETED_OBJECTS,
      ctx._deletedObjects.map((e) => e.toXml()).toList(),
    );
    return xml.XmlDocument([
      xml.XmlProcessing(
          'xml', 'version="1.0" encoding="utf-8" standalone="yes"'),
      xml.XmlElement(xml.XmlName('KeePassFile'), const [], [
        metaNode,
        xml.XmlElement(
            xml.XmlName('Root'), const [], [rootGroupNode, deletedObjectsNode]),
      ]),
    ]);
  }
}

abstract class OverwriteContext {
  const OverwriteContext();
  static const noop = OverwriteContextNoop();
  void trackChange(KdbxObject object, {String? node, String? debug});
}

class OverwriteContextNoop implements OverwriteContext {
  const OverwriteContextNoop();
  @override
  void trackChange(KdbxObject object, {String? node, String? debug}) {}
}

class MergeChange {
  MergeChange({this.object, this.node, this.debug});

  final KdbxNode? object;

  /// the name of the subnode of [object].
  final String? node;
  final String? debug;

  String debugString() {
    return [node, debug].where((e) => e != null).join(' ');
  }
}

class MergeWarning {
  MergeWarning(this.debug);

  final String debug;

  @override
  String toString() {
    return debug;
  }
}

class MergeContext implements OverwriteContext {
  MergeContext({required this.objectIndex, required this.deletedObjects});
  final Map<KdbxUuid, KdbxObject> objectIndex;
  final Map<KdbxUuid, KdbxDeletedObject> deletedObjects;
  final Map<KdbxUuid, KdbxObject> merged = {};
  final List<MergeChange> changes = [];
  final List<MergeWarning> warnings = [];

  int totalChanges() {
    return deletedObjects.length + changes.length;
  }

  void markAsMerged(KdbxObject object) {
    if (merged.containsKey(object.uuid)) {
      throw StateError(
          'object was already market as merged! ${object.uuid}: $object');
    }
    merged[object.uuid] = object;
  }

  @override
  void trackChange(KdbxNode object, {String? node, String? debug}) {
    changes.add(MergeChange(
      object: object,
      node: node,
      debug: debug,
    ));
  }

  void trackWarning(String warning) {
    _logger.warning(warning, StackTrace.current);
    warnings.add(MergeWarning(warning));
  }

  String debugChanges() {
    final group = groupBy(changes, ((MergeChange element) => element.object!));

    return group.entries
        .map((e) => [
              e.key.toString(),
              ...e.value.map((e) => e.debugString()),
            ].join('\n    '))
        .join('\n');
  }

  String debugSummary() {
    return 'Changes: ${changes.length}, '
        'Deleted: ${deletedObjects.length}, '
        'Warnings: ${warnings.isEmpty ? 'None' : warnings.join(', ')}';
  }

  @override
  String toString() {
    return '$runtimeType{${debugSummary()}}';
  }
}

class KeysV4 {
  KeysV4(this.hmacKey, this.cipherKey);

  final Uint8List hmacKey;
  final Uint8List cipherKey;
}

class KdbxFormat {
  KdbxFormat([KdfCache? cache, Argon2? argon2])
      : assert(kdbxKeyCommonAssertConsistency()),
        argon2 = argon2 == null || !argon2.isImplemented
            ? const PointyCastleArgon2()
            : argon2,
        cache = cache ?? KdfCache();

  final Argon2 argon2;
  final KdfCache cache;
  static bool dartWebWorkaround = false;

  /// Compresses, encrypts and authenticates KDBX 4 bodies (and does the reverse). An app can replace it with one that
  /// does the work away from its UI, such as in a Web Worker.
  KdbxBodyTransformer bodyTransformer = const DartKdbxBodyTransformer();

  /// The progress of a [read] or [save] that is not given one: for an app to show the progress of every vault operation
  /// and keep its UI responsive without passing a [KdbxProgress] everywhere
  KdbxProgress Function(KdbxOperation operation)? defaultProgress;

  /// Creates a new, empty [KdbxFile] with default settings.
  /// If [header] is not given by default a kdbx 4.1 file will be created.
  KdbxFile create(
    Credentials credentials,
    String name, {
    String? generator,
    KdbxHeader? header,
  }) {
    header ??= KdbxHeader.createV4_1();
    final ctx = KdbxReadWriteContext(header: header);
    final meta = KdbxMeta.create(
      databaseName: name,
      ctx: ctx,
      generator: generator,
    );
    final rootGroup = KdbxGroup.create(ctx: ctx, parent: null, name: name);
    final body = KdbxBody.create(meta, rootGroup);
    return KdbxFile(
      ctx,
      this,
      credentials,
      header,
      body,
    );
  }

  /// Reads a file.
  ///
  /// [progress] (or else [defaultProgress]) is told how far the read has got, and makes it pause between slices of
  /// work so that the app stays responsive.
  Future<KdbxFile> read(Uint8List input, Credentials credentials,
      {KdbxProgress? progress}) async {
    progress ??=
        defaultProgress?.call(KdbxOperation.read) ?? KdbxProgress.none();
    var success = false;
    progress.start();
    try {
      final reader = ReaderHelper(input);
      final header = KdbxHeader.read(reader);
      final KdbxFile file;
      if (header.version.major == KdbxVersion.V3.major) {
        file = await _loadV3(header, reader, credentials, progress);
      } else if (header.version.major == KdbxVersion.V4.major) {
        file = await _loadV4(header, reader, credentials, progress);
      } else {
        _logger.finer('Unsupported version for $header');
        throw KdbxUnsupportedException('Unsupported kdbx version '
            '${header.version}.'
            ' Only 3.x and 4.x is supported.');
      }
      success = true;
      return file;
    } finally {
      progress.done(success: success);
    }
  }

  /// How a read's time is divided between its stages, roughly as it is spent: deriving the key, checking, decrypting
  /// and decompressing, decoding the UTF-8, parsing the XML, decrypting the protected values and building the model
  static const _readKeysEnd = 0.03;
  static const _readBodyEnd = 0.20;
  static const _readDecodeEnd = 0.25;
  static const _readParseEnd = 0.55;
  static const _readProtectedEnd = 0.62;

  static KdbxBodyParams _bodyParams(KdbxHeader header, KeysV4 keys) {
    final cipher = header.cipher;
    if (cipher == null) {
      throw UnsupportedError('Unsupported cipher');
    }
    return KdbxBodyParams(
      cipher: cipher,
      cipherKey: keys.cipherKey,
      iv: header.fields[HeaderFields.EncryptionIV]!.bytes,
      hmacKey: keys.hmacKey,
      compressed: header.compression == Compression.gzip,
    );
  }

  /// The XML of a file read into its model: the UTF-8 decoded, the XML parsed and the model built in slices of work
  /// between which [progress] pauses
  Future<KdbxBody> _loadXmlBytes(KdbxReadWriteContext ctx, KdbxHeader header,
      Uint8List xmlBytes, KdbxProgress progress) async {
    final xmlString = await decodeUtf8InSlices(
        xmlBytes, progress.stage(_readBodyEnd, _readDecodeEnd));
    final document = await parseXmlDocumentInSlices(
        xmlString, progress.stage(_readDecodeEnd, _readParseEnd));
    return _processParsedXml(
      ctx,
      header,
      document,
      progress.stage(_readParseEnd, _readProtectedEnd),
      progress.stage(_readProtectedEnd, 1),
    );
  }

  /// `utf8.decode(bytes)`, a piece at a time, with a pause between pieces when [stage] has one due
  @visibleForTesting
  static Future<String> decodeUtf8InSlices(
      Uint8List bytes, KdbxProgressStage stage) async {
    const piece = 1 << 20;
    stage.begin();
    if (bytes.length <= piece) {
      return utf8.decode(bytes);
    }
    final text = StringBuffer();
    var start = 0;
    while (start < bytes.length) {
      var end = start + piece < bytes.length ? start + piece : bytes.length;
      // Not in the middle of a character: back to the first byte of a sequence (continuation bytes are 10xxxxxx)
      final limit = end;
      while (end < bytes.length && end > start && (bytes[end] & 0xC0) == 0x80) {
        end--;
      }
      if (end == start) {
        // Not UTF-8 at all: decoding it fails as decoding the whole would
        end = limit;
      }
      text.write(utf8.decode(Uint8List.sublistView(bytes, start, end)));
      start = end;
      if (stage.due) {
        await stage.pause(start, bytes.length);
      }
    }
    stage.end();
    return text.toString();
  }

//TODO: perf:
/*
1. we do the XML parsing twice. This takes a long time. I think this is now resolved.

2. The XML parsing happens in one big chunk - this occupies the microtask loop for hundreds or thousands of ms and thus causes immense UI jank. 

https://github.com/renggli/dart-xml says that import 'package:xml/xml_events.dart'; can be  used to get a stream API for handling large XML files. There is no documentation on how to use this to avoid long-running microtasks but perhaps the examples in the readme and these files might give some clues.

parseEvents(bookshelfXml)
    .whereType<XmlTextEvent>()
    .map((event) => event.text.trim())
    .where((text) => text.isNotEmpty)
    .forEach(print);
 
https://github.com/renggli/dart-xml/blob/50f4ee4aec6eac8225b5d3e710f98a9f1c16560e/example/ip_api.dart
https://github.com/renggli/dart-xml/blob/main/example/xml_flatten.dart
*/
  Future<List<KdbxFile>> readTwice(
      Uint8List input, Credentials credentials) async {
    final reader = ReaderHelper(input);
    final header1 = KdbxHeader.read(reader);
    reader.pos = 0;
    final header2 = KdbxHeader.read(reader);
    if (header1.version.major == KdbxVersion.V4.major) {
      final decrypted =
          await _loadV4PreDecryption(header1, reader, credentials);
      final contentReader1 = ReaderHelper(decrypted);
      final contentReader2 = ReaderHelper(decrypted);
      await _loadV4PostDecryptionInnerHeader(
          header1, decrypted, contentReader1);
      final firstDocument = await _loadV4PostDecryptionDocument(
          header1, decrypted, contentReader1);
      final first = await _loadV4PostDecryptionKdbxFile(
          header1, credentials, firstDocument);
      await _loadV4PostDecryptionInnerHeader(
          header2, decrypted, contentReader2);
      final second = await _loadV4PostDecryptionKdbxFile(
          header2, credentials, firstDocument.copy());
      return [first, second];
    } else {
      _logger.finer('Unsupported version for $header1');
      throw KdbxUnsupportedException('Unsupported kdbx version '
          '${header1.version}.'
          ' Only 4.x is supported.');
    }
  }

  /// Saves the given file.
  ///
  /// [progress] (or else [defaultProgress]) is told how far the save has got, and makes it pause between slices of
  /// work so that the app stays responsive. Objects changed while it pauses keep their changes: an object changed after
  /// its XML was written stays dirty, for the next save.
  Future<Uint8List> save(KdbxFile file, {KdbxProgress? progress}) async {
    _logger.finer('Saving ${file.body.rootGroup.uuid} '
        '(locked: ${file.saveLock.locked})');
    return file.saveLock.synchronized(() => _saveSynchronized(
        file,
        progress ??
            defaultProgress?.call(KdbxOperation.save) ??
            KdbxProgress.none()));
  }

  Future<Uint8List> _saveSynchronized(
      KdbxFile file, KdbxProgress progress) async {
    final body = file.body;
    final header = file.header;

    final output = BytesBuilder();
    final writer = WriterHelper(output);

    var saved = false;
    progress.start();
    try {
      // Regular maintenance such as removing old history entries and unused binaries/icons
      body.cleanup();

      header.generateSalts();
      header.write(writer);
      final headerHash =
          (crypto.sha256.convert(writer.output.toBytes()).bytes as Uint8List);

      if (file.header.version < KdbxVersion.V3) {
        throw UnsupportedError('Unsupported version ${header.version}');
      } else if (file.header.version < KdbxVersion.V4) {
        final streamKey =
            file.header.fields[HeaderFields.ProtectedStreamKey]!.bytes;
        final gen = ProtectedSaltGenerator(streamKey);

        body.meta.headerHash.set(headerHash.buffer);
        await body.writeV3(writer, file, gen, progress);
      } else if (header.version.major == KdbxVersion.V4.major) {
        final headerBytes = writer.output.toBytes();
        writer.writeBytes(headerHash);
        final gen = _createProtectedSaltGenerator(header);
        final keys = await _computeKeysV4(header, file.credentials);
        final headerHmac = _getHeaderHmac(headerBytes, keys.hmacKey);
        writer.writeBytes(headerHmac.bytes as Uint8List);
        await body.writeV4(writer, file, gen, keys, progress);
      } else {
        throw UnsupportedError('Unsupported version ${header.version}');
      }
      saved = true;
    } finally {
      // Objects changed after the XML was written (the save pauses between slices of work, and awaits compression and
      // key derivation) stay dirty
      file.endSave(saved: saved);
      progress.done(success: saved);
    }
    return output.toBytes();
  }

  Future<KdbxFile> _loadV3(KdbxHeader header, ReaderHelper reader,
      Credentials credentials, KdbxProgress progress) async {
    final masterKey = await _generateMasterKeyV3(header, credentials);
    progress.report(_readKeysEnd);
    final encryptedPayload = reader.readRemaining();
    final content = _decryptContent(header, masterKey, encryptedPayload);
    final blocks = HashedBlockReader.readBlocks(ReaderHelper(content));

    _logger.finer('compression: ${header.compression}');
    final ctx = KdbxReadWriteContext(header: header);
    final xmlBytes = header.compression == Compression.gzip
        ? await gzipDecodeAsync(blocks)
        : blocks;
    progress.report(_readBodyEnd);
    return KdbxFile(ctx, this, credentials, header,
        await _loadXmlBytes(ctx, header, xmlBytes, progress));
  }

  /// Checks the header, derives the keys and decodes the body ([bodyTransformer]): the inner header and the XML
  Future<Uint8List> _loadV4PreDecryption(
      KdbxHeader header, ReaderHelper reader, Credentials credentials,
      [KdbxProgress? progress]) async {
    final headerBytes = reader.byteData.sublist(0, header.endPos);
    final hash = crypto.sha256.convert(headerBytes).bytes;
    final actualHash = reader.readBytes(hash.length);
    if (!ByteUtils.eq(hash, actualHash)) {
      _logger.fine('Does not match ${ByteUtils.toHexList(hash)} '
          'vs ${ByteUtils.toHexList(actualHash)}');
      throw KdbxCorruptedFileException('Header hash does not match.');
    }
//    _logger
//        .finest('KdfParameters: ${header.readKdfParameters.toDebugString()}');
    _logger.finest('Header hash matches.');
    final keys = await _computeKeysV4(header, credentials);
    final headerHmac =
        _getHeaderHmac(reader.byteData.sublist(0, header.endPos), keys.hmacKey);
    final expectedHmac = reader.readBytes(headerHmac.bytes.length);
//    _logger.fine('Expected: ${ByteUtils.toHexList(expectedHmac)}');
//    _logger.fine('Actual  : ${ByteUtils.toHexList(headerHmac.bytes)}');
    if (!ByteUtils.eq(headerHmac.bytes, expectedHmac)) {
      throw KdbxInvalidKeyException();
    }
    progress?.report(_readKeysEnd);
    _logger.finer('compression: ${header.compression}');
    if (header.compression != Compression.gzip) {
      throw StateError('Kdbx4 without compression is not yet supported.');
    }
    final content = await bodyTransformer.decode(
        reader.readRemaining(), _bodyParams(header, keys));
    progress?.report(_readBodyEnd);
    return content;
  }

  Future<void> _loadV4PostDecryptionInnerHeader(
      KdbxHeader header, Uint8List content, ReaderHelper reader) async {
    final innerHeader =
        KdbxHeader.readInnerHeaderFields(reader, header.version);
    header.innerHeader.updateFrom(innerHeader);
    return;
  }

  Future<XmlDocument> _loadV4PostDecryptionDocument(
      KdbxHeader header, Uint8List content, ReaderHelper reader) async {
    final xml = utf8.decode(reader.readRemaining());
    return parseXmlDocument(xml);
  }

  // Future<KdbxFile> _loadV4PostDecryptionTwice(
  //     KdbxHeader header, Credentials credentials, Uint8List content) async {
  //   final contentReader = ReaderHelper(content);
  //   final innerHeader =
  //       KdbxHeader.readInnerHeaderFields(contentReader, header.version);
  //   header.innerHeader.updateFrom(innerHeader);
  //   final xml = utf8.decode(contentReader.readRemaining());
  //   final document = XmlDocument.parse(xml);
  //   final context = KdbxReadWriteContext(binaries: [], header: header);
  //   final body = _processParsedXml(context, header, document);
  //   return KdbxFile(context, this, credentials, header, body);
  // }

  Future<KdbxFile> _loadV4PostDecryptionKdbxFile(
      KdbxHeader header, Credentials credentials, XmlDocument document) async {
    final context = KdbxReadWriteContext(header: header);
    final body = await _processParsedXml(context, header, document);
    return KdbxFile(context, this, credentials, header, body);
  }

  Future<KdbxFile> _loadV4(KdbxHeader header, ReaderHelper reader,
      Credentials credentials, KdbxProgress progress) async {
    final content =
        await _loadV4PreDecryption(header, reader, credentials, progress);
    final contentReader = ReaderHelper(content);
    final innerHeader =
        KdbxHeader.readInnerHeaderFields(contentReader, header.version);
    header.innerHeader.updateFrom(innerHeader);
    final context = KdbxReadWriteContext(header: header);
    return KdbxFile(
        context,
        this,
        credentials,
        header,
        await _loadXmlBytes(
            context, header, contentReader.readRemaining(), progress));
  }

  Uint8List hmacBlockTransformerEncrypt(Uint8List hmacKey, Uint8List data) {
    final writer = WriterHelper();
    final reader = ReaderHelper(data);
    const blockSize = 1024 * 1024;
    var blockIndex = 0;
    while (true) {
      final blockData = reader.readBytesUpTo(blockSize);
      final calculatedHash = _hmacHashForBlock(hmacKey, blockIndex, blockData);
      writer.writeBytes(calculatedHash);
      writer.writeUint32(blockData.length);
      if (blockData.isEmpty) {
//        writer.writeUint32(0);
        return writer.output.toBytes();
      }
      writer.writeBytes(blockData);
      blockIndex++;
    }
  }

  Uint8List _hmacKeyForBlockIndex(Uint8List hmacKey, int blockIndex) {
    final blockKeySrc = WriterHelper()
      ..writeUint64(blockIndex)
      ..writeBytes(hmacKey);
    return crypto.sha512.convert(blockKeySrc.output.toBytes()).bytes
        as Uint8List;
  }

  Uint8List _hmacHashForBlock(
      Uint8List hmacKey, int blockIndex, Uint8List blockData) {
    final blockKey = _hmacKeyForBlockIndex(hmacKey, blockIndex);
    final tmp = WriterHelper();
    tmp.writeUint64(blockIndex);
    tmp.writeInt32(blockData.length);
    tmp.writeBytes(blockData);
//      _logger.fine('blockHash: ${ByteUtils.toHexList(tmp.output.toBytes())}');
//      _logger.fine('blockKey: ${ByteUtils.toHexList(blockKey.bytes)}');
    final hmac = crypto.Hmac(crypto.sha256, blockKey);
    final calculatedHash = hmac.convert(tmp.output.toBytes());
    return calculatedHash.bytes as Uint8List;
  }

  Uint8List hmacBlockTransformer(Uint8List hmacKey, ReaderHelper reader) {
    final ret = <int>[];
    var blockIndex = 0;
    while (true) {
      final blockHash = reader.readBytes(32);
      final blockLength = reader.readUint32();
      final blockBytes = reader.readBytes(blockLength);
      final calculatedHash = _hmacHashForBlock(hmacKey, blockIndex, blockBytes);
//      _logger
//          .fine('CalculatedHash: ${ByteUtils.toHexList(calculatedHash.bytes)}');
      if (!ByteUtils.eq(blockHash, calculatedHash)) {
        throw KdbxCorruptedFileException('Invalid hash block.');
      }

      if (blockLength < 1) {
        return Uint8List.fromList(ret);
      }
      blockIndex++;
      ret.addAll(blockBytes);
    }
  }

  Uint8List decrypt(
      KdbxHeader header, Uint8List encrypted, Uint8List cipherKey) {
    final cipher = header.cipher;
    if (cipher == Cipher.aes) {
      _logger.fine('We need AES');
      final result = _decryptContentV4(header, cipherKey, encrypted);
      return result;
    } else if (cipher == Cipher.chaCha20) {
      _logger.fine('We need chacha20');
//      throw UnsupportedError('chacha20 not yet supported $cipherId');
      return transformContentV4ChaCha20(header, encrypted, cipherKey);
    } else {
      throw UnsupportedError('Unsupported cipherId $cipher');
    }
  }

  Uint8List transformContentV4ChaCha20(
      KdbxHeader header, Uint8List encrypted, Uint8List cipherKey) {
    final encryptionIv = header.fields[HeaderFields.EncryptionIV]!.bytes;
    final engine = ChaCha7539Engine()
      ..init(false, ParametersWithIV(KeyParameter(cipherKey), encryptionIv));
    return engine.process(encrypted);
  }

//  Uint8List _transformDataV4Aes() {
//  }

  crypto.Digest _getHeaderHmac(Uint8List headerBytes, Uint8List key) {
    final writer = WriterHelper()
      ..writeUint32(0xffffffff)
      ..writeUint32(0xffffffff)
      ..writeBytes(key);
    final hmacKey = crypto.sha512.convert(writer.output.toBytes()).bytes;
    final src = headerBytes;
    final hmacKeyStuff = crypto.Hmac(crypto.sha256, hmacKey);
    return hmacKeyStuff.convert(src);
  }

  Future<KeysV4> _computeKeysV4(
      KdbxHeader header, Credentials credentials) async {
    final masterSeed = header.fields[HeaderFields.MasterSeed]!.bytes;
    final kdfParameters = header.readKdfParameters;
    if (masterSeed.length != 32) {
      throw const FormatException('Master seed must be 32 bytes.');
    }

    final credentialHash = credentials.getHash();
    final key = await KeyEncrypterKdf(argon2, cache)
        .encrypt(credentialHash, kdfParameters);

//    final keyWithSeed = Uint8List(65);
//    keyWithSeed.replaceRange(0, masterSeed.length, masterSeed);
//    keyWithSeed.replaceRange(
//        masterSeed.length, masterSeed.length + key.length, key);
//    keyWithSeed[64] = 1;
    final keyWithSeed = masterSeed + key + Uint8List.fromList([1]);
    assert(keyWithSeed.length == 65);
    final cipher = crypto.sha256.convert(keyWithSeed.sublist(0, 64));
    final hmacKey = crypto.sha512.convert(keyWithSeed);

    return KeysV4(hmacKey.bytes as Uint8List, cipher.bytes as Uint8List);
  }

  ProtectedSaltGenerator _createProtectedSaltGenerator(KdbxHeader header) {
    final protectedValueEncryption = header.innerRandomStreamEncryption;
    final streamKey = header.protectedStreamKey;
    if (protectedValueEncryption == ProtectedValueEncryption.salsa20) {
      return ProtectedSaltGenerator(streamKey);
    } else if (protectedValueEncryption == ProtectedValueEncryption.chaCha20) {
      return ProtectedSaltGenerator.chacha20(streamKey);
    } else {
      throw KdbxUnsupportedException(
          'Inner encryption: $protectedValueEncryption');
    }
  }

  /// The elements that hold the many parts of a vault, which reading scans a part at a time
  static const _containers = {'KeePassFile', 'Root', KdbxXml.NODE_GROUP};

  /// Builds the model from [document]. [protectedStage] and [modelStage] pause between slices of work: decrypting the
  /// protected values, and reading the entries.
  Future<KdbxBody> _processParsedXml(
      KdbxReadWriteContext ctx, KdbxHeader header, XmlDocument document,
      [KdbxProgressStage? protectedStage,
      KdbxProgressStage? modelStage]) async {
    protectedStage ??= KdbxProgress.none().stage(0, 1);
    modelStage ??= KdbxProgress.none().stage(0, 1);
    final gen = _createProtectedSaltGenerator(header);

    KdbxReadWriteContext.setKdbxContextForNode(document, ctx);

    // In document order: the protected values are decrypted with one stream. The parts that can hold them are each
    // child of the document, Root and every group that is not one of those itself (entries, mostly), scanned one at a
    // time.
    protectedStage.begin();
    final parts = <XmlElement>[];
    void collect(XmlNode container) {
      for (final child in container.children) {
        if (child is XmlElement) {
          if (_containers.contains(child.name.qualified)) {
            collect(child);
          } else {
            parts.add(child);
          }
        }
      }
    }

    collect(document);
    final protectedNodes = <XmlElement>[];
    void addIfProtected(XmlElement el) {
      if (el.attributeValue(KdbxXml.ATTR_PROTECTED)?.toLowerCase() == 'true') {
        protectedNodes.add(el);
      }
    }

    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      if (part.name.qualified == KdbxXml.NODE_VALUE) {
        addIfProtected(part);
      }
      XmlUtils.forEachDescendantElement(
          part, KdbxXml.NODE_VALUE, addIfProtected);
      if (protectedStage.due) {
        await protectedStage.pause(i + 1, parts.length * 2);
      }
    }
    for (var i = 0; i < protectedNodes.length; i++) {
      final el = protectedNodes[i];
      if (protectedStage.due) {
        await protectedStage.pause(
            protectedNodes.length + i, protectedNodes.length * 2);
      }
      try {
        final pw = gen.decryptBase64(el.textContent.trim());
        if (pw == null) {
          continue;
        }
        KdbxFile.protectedValues[el] = ProtectedValue.fromString(pw);
      } catch (e, stackTrace) {
        final stringKey =
            el.parentElement!.singleElement(KdbxXml.NODE_KEY)?.text;
        final uuid = el.parentElement?.parentElement
            ?.singleElement(KdbxXml.NODE_UUID)
            ?.text;
        _logger.severe(
            'Error while decoding protected value in '
            '{${el.breadcrumbsNames()}} of key'
            ' {$stringKey} of entry {$uuid}.',
            e,
            stackTrace);

        rethrow;
      }
    }
    protectedStage.end();

    modelStage.begin();
    final keePassFile = document.findElements('KeePassFile').single;
    final meta = keePassFile.findElements('Meta').single;
    final root = keePassFile.findElements('Root').single;

    final kdbxMeta = KdbxMeta.read(meta, ctx);
    // kdbx < 4 has binaries in the meta section, >= 4 in the binary header.
    final binaries = kdbxMeta.binaries?.isNotEmpty == true
        ? kdbxMeta.binaries!
        : header.innerHeader.binaries
            .map((e) => KdbxBinary.readBinaryInnerHeader(e));

    final deletedObjects = root
            .findElements(KdbxXml.NODE_DELETED_OBJECTS)
            .singleOrNull
            ?.let((el) => el
                .findElements(KdbxDeletedObject.NODE_NAME)
                .map((node) => KdbxDeletedObject.read(node, ctx))) ??
        [];
    ctx.initContext(binaries, deletedObjects);

    // The groups first, then their entries a few at a time
    final unreadEntries = <(KdbxGroup, XmlElement)>[];
    final rootGroup = KdbxGroup.read(
        ctx, null, root.findElements(KdbxXml.NODE_GROUP).single,
        unreadEntries: unreadEntries);
    await KdbxGroup.readEntries(ctx, unreadEntries, modelStage);
    modelStage.end();
    _logger.fine('successfully read Meta.');
    return KdbxBody.read(keePassFile, kdbxMeta, rootGroup);
  }

  Uint8List _decryptContent(
      KdbxHeader header, Uint8List masterKey, Uint8List encryptedPayload) {
    final encryptionIv = header.fields[HeaderFields.EncryptionIV]!.bytes;
    final decryptCipher = CBCBlockCipher(AESEngine());
    decryptCipher.init(
        false, ParametersWithIV(KeyParameter(masterKey), encryptionIv));
    _logger.finer('decrypting ${encryptedPayload.length} with block size '
        '${decryptCipher.blockSize}');
    final paddedDecrypted =
        AesHelper.processBlocks(decryptCipher, encryptedPayload);

    final streamStart = header.fields[HeaderFields.StreamStartBytes]!.bytes;

    if (paddedDecrypted.lengthInBytes < streamStart.lengthInBytes) {
      _logger.warning(
          'decrypted content was shorter than expected stream start block.');
      throw KdbxInvalidKeyException();
    }

    if (!ByteUtils.eq(
        streamStart, paddedDecrypted.sublist(0, streamStart.lengthInBytes))) {
      throw KdbxInvalidKeyException();
    }

    final decrypted = AesHelper.unpad(paddedDecrypted);

    // ignore: unnecessary_cast
    final content = decrypted.sublist(streamStart.lengthInBytes) as Uint8List;
    return content;
  }

  Uint8List _decryptContentV4(
      KdbxHeader header, Uint8List cipherKey, Uint8List encryptedPayload) {
    final encryptionIv = header.fields[HeaderFields.EncryptionIV]!.bytes;

    final decryptCipher = CBCBlockCipher(AESEngine());
    decryptCipher.init(
        false, ParametersWithIV(KeyParameter(cipherKey), encryptionIv));
    _logger.finer('decrypting ${encryptedPayload.length} with block size '
        '${decryptCipher.blockSize}');
    final paddedDecrypted =
        AesHelper.processBlocks(decryptCipher, encryptedPayload);

    final decrypted = AesHelper.unpad(paddedDecrypted);
    return decrypted;
  }

  static Future<Uint8List> _generateMasterKeyV3(
      KdbxHeader header, Credentials credentials) async {
    final rounds = header.v3KdfTransformRounds;
    final seed = header.fields[HeaderFields.TransformSeed]!.bytes;
    final masterSeed = header.fields[HeaderFields.MasterSeed]!.bytes;
    _logger.finer(
        'Rounds: $rounds (${ByteUtils.toHexList(header.fields[HeaderFields.TransformRounds]!.bytes)})');
    final transformedKey = await KeyEncrypterKdf.encryptAesAsync(
        EncryptAesArgs(seed, credentials.getHash(), rounds));

    final masterKey = crypto.sha256
        .convert(Uint8List.fromList(masterSeed + transformedKey))
        .bytes as Uint8List;
    return masterKey;
  }

  static Uint8List _encryptDataAes(
      Uint8List masterKey, Uint8List payload, Uint8List encryptionIv) {
    final encryptCipher = CBCBlockCipher(AESEngine());
    encryptCipher.init(
        true, ParametersWithIV(KeyParameter(masterKey), encryptionIv));
    return AesHelper.processBlocks(
        encryptCipher, AesHelper.pad(payload, encryptCipher.blockSize));
  }
}
