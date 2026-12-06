import 'dart:collection';

import 'package:kdbx/kdbx.dart';
import 'package:kdbx/src/internal/extension_utils.dart';
import 'package:kdbx/src/kdbx_entry.dart';
import 'package:kdbx/src/kdbx_format.dart';
import 'package:kdbx/src/kdbx_xml.dart';
import 'package:logging/logging.dart';
import 'package:xml/xml.dart';

import 'kdbx_object.dart';

final _logger = Logger('kdbx_group');

class KdbxGroup extends KdbxObject {
  KdbxGroup.create({
    required KdbxReadWriteContext ctx,
    required KdbxGroup? parent,
    required String? name,
  }) : super.create(
          ctx,
          parent?.file,
          KdbxXml.NODE_GROUP,
          parent,
        ) {
    this.name.set(name);
    icon.set(KdbxIcon.Folder);
    expanded.set(true);
  }

  /// Reads the group, its groups and its entries from [node]. With [unreadEntries], the entries of this group and of
  /// every group in it are not read but added to that list, in document order, for the caller to read later
  /// ([readEntries]), a few at a time.
  KdbxGroup.read(KdbxReadWriteContext ctx, KdbxGroup? parent, XmlElement node,
      {List<(KdbxGroup, XmlElement)>? unreadEntries})
      : super.read(ctx, parent, node) {
    node
        .findElements(KdbxXml.NODE_GROUP)
        .map((el) => KdbxGroup.read(ctx, this, el, unreadEntries: unreadEntries))
        .forEach(_groups.add);
    final entryNodes = node.findElements('Entry');
    if (unreadEntries != null) {
      unreadEntries.addAll(entryNodes.map((el) => (this, el)));
    } else {
      entryNodes.map((el) => KdbxEntry.read(ctx, this, el)).forEach(_entries.add);
    }
  }

  /// Reads the entries that [KdbxGroup.read] left in `unreadEntries` into their groups, in slices of work between which
  /// [stage] pauses. Each group gets its entries in document order, as when they are read with the group.
  static Future<void> readEntries(KdbxReadWriteContext ctx,
      List<(KdbxGroup, XmlElement)> unreadEntries, KdbxProgressStage stage) async {
    for (var i = 0; i < unreadEntries.length; i++) {
      final (group, node) = unreadEntries[i];
      group._entries.add(KdbxEntry.read(ctx, group, node));
      if (stage.due) {
        await stage.pause(i + 1, unreadEntries.length);
      }
    }
  }

  @override
  Set<String> get xmlChildrenBuiltOnSave =>
      const {'Times', KdbxXml.NODE_CUSTOM_DATA, 'Group', 'Entry'};

  @override
  XmlElement toXml() => _completeXml(super.toXml(), const {});

  /// As [toXml], but uses the XML of the entries in [builtEntries] (from [KdbxEntry.toXml]) rather than building it
  XmlElement toXmlUsing(Map<KdbxEntry, XmlElement> builtEntries) =>
      _completeXml(super.toXml(), builtEntries);

  XmlElement _completeXml(
      XmlElement el, Map<KdbxEntry, XmlElement> builtEntries) {
    el.replaceSingle(customData.toXml());

    if (ctx.version < KdbxVersion.V4_1) {
      XmlUtils.removeChildrenByName(el, KdbxXml.NODE_TAGS);
      XmlUtils.removeChildrenByName(el, KdbxXml.NODE_PREVIOUS_PARENT_GROUP);
    }

    XmlUtils.removeChildrenByName(el, 'Group');
    XmlUtils.removeChildrenByName(el, 'Entry');
    el.children.addAll(groups.values.map((g) => g.toXmlUsing(builtEntries)));
    el.children
        .addAll(_entries.values.map((e) => builtEntries[e] ?? e.toXml()));
    return el;
  }

  /// Returns all groups plus this group itself.
  LinkedHashMap<String, KdbxGroup> getAllGroups({bool enterRecycleBin = true}) {
    // ignore: prefer_collection_literals
    final flattenedGroups = LinkedHashMap<String, KdbxGroup>();

    if (!enterRecycleBin && uuid == file?.recycleBin?.uuid) {
      return flattenedGroups;
    }

    groups.forEach((key, value) {
      flattenedGroups
          .addAll(value.getAllGroups(enterRecycleBin: enterRecycleBin));
    });
    return flattenedGroups..add(this);
  }

  /// Returns all entries of this group and all sub groups.
  LinkedHashMap<String, KdbxEntry> getAllEntries(
      {bool enterRecycleBin = true}) {
    // ignore: prefer_collection_literals
    final flattenedEntries = LinkedHashMap<String, KdbxEntry>();
    final binUuid = file?.recycleBin?.uuid;

    groups.forEach((key, value) {
      if (enterRecycleBin || value.uuid != binUuid) {
        flattenedEntries
            .addAll(value.getAllEntries(enterRecycleBin: enterRecycleBin));
      }
    });
    return flattenedEntries..addAll(entries);
  }

  // LinkedHashMap<String, KdbxEntry> getAllEntries() =>
  //     getAllGroups().expand((g) => g.entries).findByUuid(uuid)(growable: false);

  UnmodifiableMapView<String, KdbxGroup> get groups =>
      UnmodifiableMapView(_groups);
  final LinkedHashMap<String, KdbxGroup> _groups =
      LinkedHashMap<String, KdbxGroup>();

  UnmodifiableMapView<String, KdbxEntry> get entries =>
      UnmodifiableMapView(_entries);
  final LinkedHashMap<String, KdbxEntry> _entries =
      LinkedHashMap<String, KdbxEntry>();

  void addEntry(KdbxEntry entry) {
    if (entry.parent != this) {
      throw StateError(
          'Invalid operation. Trying to add entry which is already in another group.');
    }
    assert(_entries.findByUuid(entry.uuid) == null,
        'must not already be in this group.');
    modify(() => _entries.add(entry));
  }

  void addGroup(KdbxGroup group) {
    if (group.parent != this) {
      throw StateError(
          'Invalid operation. Trying to add group which is already in another group.');
    }
    modify(() => _groups.add(group));
  }

  /// returns all parents recursively including this group.
  List<KdbxGroup> get breadcrumbs => [...?parent?.breadcrumbs, this];

  StringNode get name => StringNode(this, 'Name');

  StringNode get notes => StringNode(this, 'Notes');

//  String get name => text('Name') ?? '';
  NullableBooleanNode get expanded => NullableBooleanNode(this, 'IsExpanded');

  StringNode get defaultAutoTypeSequence =>
      StringNode(this, 'DefaultAutoTypeSequence');

  NullableBooleanNode get enableAutoType =>
      NullableBooleanNode(this, 'EnableAutoType');

  NullableBooleanNode get enableSearching =>
      NullableBooleanNode(this, 'EnableSearching');

  UuidNode get lastTopVisibleEntry => UuidNode(this, 'LastTopVisibleEntry');

  @override
  void import(KdbxGroup other, Map<KdbxUuid, KdbxUuid> uuidMap) {
    for (final otherGroup in other._groups.values) {
      _importGroup(otherGroup, uuidMap).import(otherGroup, uuidMap);
    }
    for (final otherEntry in other._entries.values) {
      _importEntry(otherEntry, uuidMap);
    }
  }

  /// [import] in slices of work: [slices] pauses between entries
  Future<void> importInSlices(KdbxGroup other, Map<KdbxUuid, KdbxUuid> uuidMap,
      KdbxEntrySlices slices) async {
    // Copies, so that a change to the other file while this pauses cannot break the iteration
    for (final otherGroup in other._groups.values.toList()) {
      await _importGroup(otherGroup, uuidMap)
          .importInSlices(otherGroup, uuidMap, slices);
    }
    for (final otherEntry in other._entries.values.toList()) {
      _importEntry(otherEntry, uuidMap);
      if (slices.tick()) {
        await slices.pause();
      }
    }
  }

  KdbxGroup _importGroup(KdbxGroup other, Map<KdbxUuid, KdbxUuid> uuidMap) {
    final group =
        KdbxGroup.create(ctx: ctx, parent: this, name: other.name.get())
          ..forceSetUuid(KdbxUuid.random())
          ..let((x) => addGroup(x))
          .._overwriteFrom(const OverwriteContextNoop(), other);
    uuidMap[other.uuid] = group.uuid;
    return group;
  }

  void _importEntry(KdbxEntry other, Map<KdbxUuid, KdbxUuid> uuidMap) {
    final entry = other.cloneInto(this, withNewUuid: true);
    uuidMap[other.uuid] = entry.uuid;
    entry.import(other, uuidMap);
  }

  @override
  void merge(MergeContext mergeContext, KdbxGroup other) {
    _mergeOwnFields(mergeContext, other);
    for (final otherGroup in other._groups.values) {
      _mergeTarget<KdbxGroup>(mergeContext, _groups, otherGroup,
              importToHere: (other) => _groupForMerge(mergeContext, other))
          ?.merge(mergeContext, otherGroup);
    }
    for (final otherEntry in other._entries.values) {
      _mergeTarget<KdbxEntry>(mergeContext, _entries, otherEntry,
              importToHere: (other) => other.cloneInto(this))
          ?.merge(mergeContext, otherEntry);
    }
    mergeContext.markAsMerged(this);
  }

  /// [merge] in slices of work: [slices] pauses between entries. The result is the same.
  Future<void> mergeInSlices(MergeContext mergeContext, KdbxGroup other,
      KdbxEntrySlices slices) async {
    _mergeOwnFields(mergeContext, other);
    // Copies, so that a change to the other file while this pauses cannot break the iteration
    for (final otherGroup in other._groups.values.toList()) {
      await _mergeTarget<KdbxGroup>(mergeContext, _groups, otherGroup,
              importToHere: (other) => _groupForMerge(mergeContext, other))
          ?.mergeInSlices(mergeContext, otherGroup, slices);
    }
    for (final otherEntry in other._entries.values.toList()) {
      _mergeTarget<KdbxEntry>(mergeContext, _entries, otherEntry,
              importToHere: (other) => other.cloneInto(this))
          ?.merge(mergeContext, otherEntry);
      if (slices.tick()) {
        await slices.pause();
      }
    }
    mergeContext.markAsMerged(this);
  }

  void _mergeOwnFields(MergeContext mergeContext, KdbxGroup other) {
    assertSameUuid(other, 'merge');

    if (other.wasModifiedAfter(this)) {
      _logger.finest('merge: other group was modified $uuid');
      _overwriteFrom(mergeContext, other);
    }
  }

  KdbxGroup _groupForMerge(MergeContext mergeContext, KdbxGroup other) =>
      KdbxGroup.create(ctx: ctx, parent: this, name: other.name.get())
        ..forceSetUuid(other.uuid)
        ..let((x) => addGroup(x))
        .._overwriteFrom(mergeContext, other);

  /// The object of this file that [otherObj] (a child of the other file's version of this group) is to be merged
  /// into, or null if there is none because it was deleted here
  T? _mergeTarget<T extends KdbxObject>(MergeContext mergeContext,
      LinkedHashMap<String, T> myObjects, T otherObj,
      {required T Function(T obj) importToHere}) {
    // possibilities:
    // 1. Not changed at all 👍
    // 2. Deleted in other
    // 3. Deleted in this
    // 4. Modified in other
    // 5. Modified in this
    // 6. Moved in other
    // 7. Moved in this
    // 8. Created in other
    // 9. Created in this
    // For 9, we don't need to do anything.
    // For 2, we handle it after merging all objects.

    final meObj = myObjects.findByUuid(otherObj.uuid);
    if (meObj != null) {
      // 1,4,5
      return meObj;
    }
    // 3,6,7,8
    final movedObj = mergeContext.objectIndex[otherObj.uuid];
    if (movedObj == null) {
      // 3,8
      if (mergeContext.deletedObjects.containsKey(otherObj.uuid)) {
        // 3
        return null;
      }
      // 8
      final newMeObject = importToHere(otherObj);
      mergeContext.trackChange(newMeObject, debug: 'created');
      return newMeObject;
    }
    // 6,7
    if (otherObj.wasMovedAfter(movedObj)) {
      // 6
      file!.move(movedObj, this);
      mergeContext.trackChange(movedObj, debug: 'moved');
    }
    // else 7
    return movedObj as T;
  }

  List<KdbxSubNode<dynamic>> get _overwriteNodes => [
        ...objectNodes,
        name,
        notes,
        expanded,
        defaultAutoTypeSequence,
        enableAutoType,
        enableSearching,
        lastTopVisibleEntry,
      ];

  void _overwriteFrom(OverwriteContext mergeContext, KdbxGroup other) {
    overwriteSubNodesFrom(mergeContext, _overwriteNodes, other._overwriteNodes);
    // we should probably check that [lastTopVisibleEntry] is still a
    // valid reference?
    customData.overwriteFrom(other.customData);
    times.overwriteFrom(other.times);
  }

  @override
  String toString() {
    return 'KdbxGroup{uuid=$uuid}';
  }
}

extension KdbxGroupInternal on KdbxGroup {
  void internalRemoveGroup(KdbxGroup group) {
    modify(() {
      if (_groups.remove(group.uuid.uuid) == null) {
        throw StateError('Unable to remove $group from $this (Not found)');
      }
    });
  }

  void internalRemoveEntry(KdbxEntry entry) {
    modify(() {
      if (_entries.remove(entry.uuid.uuid) == null) {
        throw StateError('Unable to remove $entry from $this (Not found)');
      }
    });
  }
}
