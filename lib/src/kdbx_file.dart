import 'dart:async';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:kdbx/kdbx.dart';
import 'package:kdbx/src/kdbx_format.dart';
import 'package:logging/logging.dart';
import 'package:quiver/check.dart';
import 'package:synchronized/synchronized.dart';
import 'package:xml/xml.dart' as xml;

final _logger = Logger('kdbx_file');

class KdbxFile {
  KdbxFile(
      this.ctx, this.kdbxFormat, this._credentials, this.header, this.body) {
    for (final obj in _allObjects) {
      obj.file = this;
    }
  }

  static final protectedValues = Expando<ProtectedValue>();

  static ProtectedValue? protectedValueForNode(xml.XmlElement node) {
    return protectedValues[node];
  }

  static void setProtectedValueForNode(
      xml.XmlElement node, ProtectedValue value) {
    protectedValues[node] = value;
  }

  final KdbxFormat kdbxFormat;
  final KdbxReadWriteContext ctx;
  Credentials _credentials;
  Credentials get credentials => _credentials;
  final KdbxHeader header;
  final KdbxBody body;
  final Set<KdbxObject> dirtyObjects = {};
  bool get isDirty => dirtyObjects.isNotEmpty;
  final StreamController<Set<KdbxObject>> _dirtyObjectsChanged =
      StreamController<Set<KdbxObject>>.broadcast();

  /// lock used by [KdbxFormat] to synchronize saves,
  /// because save actions are not thread save.
  /// see [KdbxFileInternal.saveLock].
  final Lock _saveLock = Lock();

  Stream<Set<KdbxObject>> get dirtyObjectsChanged =>
      _dirtyObjectsChanged.stream;

  Future<Uint8List> save() async {
    return kdbxFormat.save(this);
  }

  /// Marks all dirty objects as clean. Called by [KdbxFormat.save].
  void onSaved() {
    dirtyObjects.clear();
    _notifyDirtyObjectsChanged();
  }

  /// The objects changed while [KdbxFormat.save] is busy after it has written the XML (deriving the key, compressing,
  /// encrypting). Their changes are not in what it saves, so they stay dirty. `null` when no save is in progress.
  Set<KdbxObject>? _dirtiedDuringSave;

  var _dirtyNotificationScheduled = false;

  /// Tells [dirtyObjectsChanged] listeners once for all the changes made in the same microtask. A copy of
  /// [dirtyObjects] for every single change took time in proportion to the square of the number of objects changed,
  /// seconds when thousands of entries are imported.
  void _notifyDirtyObjectsChanged() {
    if (_dirtyNotificationScheduled || !_dirtyObjectsChanged.hasListener) {
      return;
    }
    _dirtyNotificationScheduled = true;
    scheduleMicrotask(() {
      _dirtyNotificationScheduled = false;
      if (!_dirtyObjectsChanged.isClosed) {
        _dirtyObjectsChanged.add(dirtyObjects.isEmpty
            ? const {}
            : UnmodifiableSetView(Set.of(dirtyObjects)));
      }
    });
  }

  Iterable<KdbxObject> get _allObjects => body.rootGroup
      .getAllGroups()
      .values
      .cast<KdbxObject>()
      .followedBy(body.rootGroup.getAllEntries().values);

  /// Takes [kdbxObject] out of [dirtyObjects] without saving anything. Only for
  /// changes that must not make the file dirty, such as
  /// `KdbxEntry.repairBrowserSettings`.
  void cleanObject(KdbxObject kdbxObject) {
    if (dirtyObjects.remove(kdbxObject)) {
      _notifyDirtyObjectsChanged();
    }
  }

  void dirtyObject(KdbxObject kdbxObject) {
    dirtyObjects.add(kdbxObject);
    _dirtiedDuringSave?.add(kdbxObject);
    _notifyDirtyObjectsChanged();
  }

  void changePassword(String password) {
    changeCredentials(Credentials(ProtectedValue(password)));
  }

  void changeCredentials(Credentials credentials) {
    _credentials = credentials;
    body.meta.masterKeyChanged.setToNow();
    header.regenerateArgon2Salt();
  }

  void dispose() {
    _dirtyObjectsChanged.close();
  }

  List<String>? _tags;

  List<String> get tags {
    _tags ??= body.rootGroup
        .getAllEntries()
        .values
        .map((e) => e.tags.get() ?? [])
        .expand((element) => element)
        .toSet()
        .toList();
    return _tags!;
  }

  void clearTagsCache() {
    _tags = null;
  }

  CachedValue<KdbxGroup>? _recycleBin;

  /// Returns the recycle bin, if it exists, null otherwise.
  KdbxGroup? get recycleBin => (_recycleBin ??= _findRecycleBin()).value;

  CachedValue<KdbxGroup> _findRecycleBin() {
    final uuid = body.meta.recycleBinUUID.get();
    if (uuid?.isNil != false) {
      return CachedValue.withNull();
    }
    try {
      return CachedValue.withValue(findGroupByUuid(uuid!));
    } catch (e, stackTrace) {
      _logger.warning(() {
        final groupDebug = body.rootGroup
            .getAllGroups()
            .values
            .map((g) => '${g.uuid}: ${g.name}')
            .join('\n');
        return 'All Groups: $groupDebug';
      });
      _logger.severe('Inconsistency error, uuid $uuid not found in groups.', e,
          stackTrace);
      return CachedValue.withNull();
    }
  }

  KdbxGroup _createRecycleBin() {
    body.meta.recycleBinEnabled.set(true);
    final group = createGroup(parent: body.rootGroup, name: 'Trash');
    group.icon.set(KdbxIcon.TrashBin);
    group.enableAutoType.set(false);
    group.enableSearching.set(false);
    body.meta.recycleBinUUID.set(group.uuid);
    _recycleBin = CachedValue.withValue(group);
    return group;
  }

  KdbxGroup getRecycleBinOrCreate() {
    return recycleBin ?? _createRecycleBin();
  }

  /// Upgrade v3 file to v4.x
  void upgrade(int majorVersion, int minorVersion) {
    checkArgument(majorVersion == 4, message: 'Must be majorVersion 4');
    body.meta.headerHash.remove();
    header.version.major == 4
        ? header.upgradeMinor(majorVersion, minorVersion)
        : header.upgrade(majorVersion, minorVersion);

    // Do this even if we were already in v4.x since some KDBX software (including
    // earlier versions of Kee Vault) skipped this step when upgrading from <v4.
    // One probably won't call this upgrade method unless the version is <4.1
    // so if there are some 4.1 files with this problem, they won't be fixed.
    // If that happens we could develop a "force upgrade" feature in the
    // user-facing software (such as Kee Vault) and tell users to activate that
    // in order to fix export compatibility with strict clients like KeePass.
    upgradeDateTimeFormatV4();

    body.meta.settingsChanged.setToNow();
  }

  void upgradeDateTimeFormatV4() {
    body.meta.databaseNameChanged.upgrade();
    body.meta.databaseDescriptionChanged.upgrade();
    body.meta.defaultUserNameChanged.upgrade();
    body.meta.masterKeyChanged.upgrade();
    body.meta.recycleBinChanged.upgrade();
    body.meta.entryTemplatesGroupChanged.upgrade();
    body.meta.settingsChanged.upgrade();
    body.rootGroup.getAllGroups().values.forEach(upgradeAllObjectTimesV4);
    body.rootGroup.getAllEntries().values.forEach(upgradeAllObjectTimesV4);
  }

  void upgradeAllObjectTimesV4(KdbxObject obj) {
    obj.times.creationTime.upgrade();
    obj.times.lastModificationTime.upgrade();
    obj.times.lastAccessTime.upgrade();
    obj.times.expiryTime.upgrade();
    obj.times.locationChanged.upgrade();

    if (obj is KdbxEntry) {
      obj.history.forEach(upgradeAllObjectTimesV4);
    }
  }

  /// Merges the given file into this file.
  /// Both files must have the same origin (ie. same root group UUID).
  MergeContext merge(KdbxFile other) {
    _startMerge(other);
    final ctx = body.merge(other.body);
    // It's important that the merge operation above does not assume that the recycle
    // bin UUID points to a valid group but once the entire merge is complete, we
    // can safely clear the cache so that if it has been changed remotely, we reflect
    // that in this file before the overall merge procedure is complete.
    invalidateCachedValues();
    return ctx;
  }

  /// [merge] in slices of work, one entry at a time, between which [progress] (or else the format's
  /// [KdbxFormat.defaultProgress]) pauses so that an app stays responsive. The result is the same.
  ///
  /// This file can change while it pauses: each entry is merged in one piece, so a change is merged as if it had been
  /// made before or after that entry's merge.
  Future<MergeContext> mergeInSlices(KdbxFile other,
      {KdbxProgress? progress}) async {
    progress ??= kdbxFormat.defaultProgress?.call(KdbxOperation.merge) ??
        KdbxProgress.none();
    var success = false;
    progress.start();
    try {
      _startMerge(other);
      final ctx = await body.mergeInSlices(other.body, progress.stage(0, 1));
      invalidateCachedValues();
      success = true;
      return ctx;
    } finally {
      progress.done(success: success);
    }
  }

  void _startMerge(KdbxFile other) {
    if (header.version < other.header.version) {
      throw KdbxUnsupportedException(
          'Kdbx version of source is newer. Upgrade file version before attempting to merge.');
    }
    if (other.body.rootGroup.uuid != body.rootGroup.uuid) {
      throw KdbxUnsupportedException(
          'Root groups of source and dest file do not match.');
    }

    if (other.body.meta.masterKeyChanged.isAfter(body.meta.masterKeyChanged)) {
      _credentials = other.credentials;
      header.writeKdfParameters(other.header.readKdfParameters);
      _logger.finest('Changing MasterKey and KDF params.');
    }
  }

  /// Imports the given file into this file, into a new group under the root.
  ///
  /// The group is named [groupName], or `Imported at <timestamp>` when that is
  /// not given. Returns the new group.
  KdbxGroup import(KdbxFile other, {String? groupName}) {
    return body.import(other.body, groupName: groupName);
  }

  /// [import] in slices of work, one entry at a time, between which [progress] (or else the format's
  /// [KdbxFormat.defaultProgress]) pauses so that an app stays responsive. The result is the same.
  Future<KdbxGroup> importInSlices(KdbxFile other,
      {String? groupName, KdbxProgress? progress}) async {
    progress ??= kdbxFormat.defaultProgress?.call(KdbxOperation.import) ??
        KdbxProgress.none();
    var success = false;
    progress.start();
    try {
      final group = await body.importInSlices(other.body, progress.stage(0, 1),
          groupName: groupName);
      success = true;
      return group;
    } finally {
      progress.done(success: success);
    }
  }

  void invalidateCachedValues() {
    _recycleBin = null;
  }
}

extension KdbxInternal on KdbxFile {
  Lock get saveLock => _saveLock;

  /// Called by [KdbxFormat.save] just before it writes the XML: what changes from then on is not in what it saves
  void beginSave() {
    _dirtiedDuringSave = {};
  }

  /// Called by [KdbxFormat.save] when it is done. If [saved], every object is clean except those changed since
  /// [beginSave].
  void endSave({required bool saved}) {
    final dirtiedDuringSave = _dirtiedDuringSave;
    _dirtiedDuringSave = null;
    if (saved) {
      dirtyObjects.retainAll(dirtiedDuringSave ?? const <KdbxObject>{});
      _notifyDirtyObjectsChanged();
    }
  }
}

class CachedValue<T> {
  CachedValue.withNull() : value = null;
  CachedValue.withValue(this.value) : assert(value != null);

  final T? value;
}
