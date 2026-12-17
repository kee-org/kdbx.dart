## preparing 1.0.0

- Merging no longer loses a custom icon that was deleted as unused in one copy
  of the file and is in use in the other, which left entries and groups with a
  `CustomIconUUID` that pointed at nothing. An icon that is already missing is
  restored by merging with a copy that still has it.
- A UUID element with no value, such as the `CustomIconUUID` left behind when a
  custom icon is cleared, is read as null instead of `KdbxUuid('')`. The UUIDs
  of objects and deleted objects are unchanged.
- Faster saving and opening of large files, with the same XML written and the
  same tree read as before (`test/xml_output_test.dart` compares the XML of
  every fixture with golden copies; `test/xml_parser_test.dart` compares the
  parser with package:xml's):
  - Saving no longer copies every element once for each group it is nested
    in: `KdbxNode.toXml` skips the children that a subclass rebuilds
    (`xmlChildrenBuiltOnSave`), and `generateXml` builds the document without
    an `XmlBuilder`, which copied the whole tree again.
  - The XML text is written by `writeXml`, which escapes only the values that
    need it and leaves those to package:xml, and read by `parseXmlDocument`,
    which builds package:xml's tree without its general (petitparser) parser
    and leaves anything unusual, errors included, to `XmlDocument.parse`.
  - Reading protected values and entries walks the children directly instead
    of with `findAllElements`, `findElements` and `text`, which are slow on the
    web. Entries that are not laid out as usual are read as before.
  - In a browser, saving and opening compress and decompress with the
    browser's own `CompressionStream` and `DecompressionStream`
    (`gzipEncodeAsync`, `gzipDecodeAsync`) instead of package:archive's pure
    Dart gzip. Browsers without them, and gzip data that the browser rejects
    but package:archive reads (data after the end of the stream), use
    package:archive as before. `KdbxBody.writeV4` now returns a `Future`.
  - Changing many objects no longer takes time in proportion to the square of
    their number: `dirtyObjectsChanged` listeners are told once for all the
    changes made in the same microtask (and nothing is copied when there are
    none), where every change used to copy the whole set of dirty objects.
- Reading and saving can work in slices so that an app stays responsive:
  `KdbxFormat.read` and `save` take a `KdbxProgress` (or use
  `KdbxFormat.defaultProgress`), which reports the fraction done and pauses
  for the event loop about every `slice` (10 ms by default). Building each
  entry's XML, protecting values, writing the XML, decoding the UTF-8,
  parsing, decrypting protected values and reading the entries all pause
  between pieces. Without a progress the work runs in one piece as before.
  The XML and the model are the same either way (`test/sliced_work_test.dart`).
  A save writes the groups as they are once every entry's XML has been
  built, so the document is always a consistent state of the vault: an entry
  added during a pause is saved, one removed is not, and one changed after
  its XML was built is saved as it was and stays dirty.
- `KdbxFile.mergeInSlices` and `importInSlices` are `merge` and `import` in
  slices, one entry at a time, with the same result
  (`test/sliced_work_test.dart`). Each entry is merged or imported in one
  piece, so a change made to the file during a pause is merged as if it had
  been made before or after that entry. `merge` no longer describes every
  change in its log messages unless they are logged.
- `KdbxFormat.bodyTransformer` (`KdbxBodyTransformer`) does the byte work of
  KDBX 4 bodies: gzip, the cipher and the HMAC block stream. The default,
  `DartKdbxBodyTransformer`, is the Dart code as before; an app can replace
  it to do the work elsewhere (a Web Worker, another isolate). `Cipher` is
  now exported. `KdbxBody.writeV3` and `writeV4` take an optional progress.
- A save no longer marks as saved the objects changed while it is still busy
  after writing the XML (key derivation for KDBX 3, compression). They stay
  dirty, so the next save includes them.
- Requires Dart 3.4 (extension types for the browser's gzip).
- Argon2id KDBX files can now be opened and saved. `KeyEncrypterKdf.encrypt`
  used to throw `KdbxUnsupportedException` for Argon2id. This needs an
  argon2_ffi native library with the Argon2id fix (kee-org/argon2_ffi
  d829415). The Linux test library `libargon2_ffi_plugin.so` was rebuilt from
  that commit, and CI builds the macOS and Windows libraries from it. The
  committed `.dll` and `.dylib` files are unchanged.
- `BrowserDbSettings` (`KeePassRPC.Config`) and `KeeVaultEmbeddedConfig`
  (`KeeVault.Config`) keep JSON members they do not model in the new
  `extraMembers` map (also in `copyWith`, `==` and `toMap`, where modelled
  members take precedence), so writing the settings no longer drops data
  written by KeePassRPC or newer clients.
- `KdbxDao.deleteEntry` and `deleteGroup` now delete permanently (recording
  the deleted objects) when the `RecycleBinEnabled` meta setting is `false`,
  as KeePass does, instead of moving the item to a (possibly new) recycle
  bin. `null` and `true` keep the previous behaviour. New getter
  `KdbxDao.isRecycleBinEnabled`.
- The maximum history size (`KdbxMeta.historyMaxSize`) is now enforced by
  `cleanup()` (which runs on every save) separately for each entry, like
  KeePass `MaintainBackups`: the oldest history items are removed until the
  entry's history is within the limit. The most recent history item is never
  removed by this rule, even if it alone exceeds the limit (it goes once a
  newer history item exists). `null` or a negative value means unlimited.
  The size of an item is estimated by the new
  `KdbxEntry.approximateSizeInBytes`, which follows KeePass 2.59
  `PwEntry.GetSize()`: a fixed 276 bytes, plus fixed amounts for each
  string, attachment, auto-type association, history item, tag and custom
  data item, plus 2 bytes per UTF-16 code unit of their text (string
  keys/values, attachment names, auto-type sequences and windows, override
  URL, tags, custom data keys/values), plus the attachment contents and the
  size of each history item. The history item count rule is unchanged
  (`null` or `<= 0` is unlimited).
- Changing `KdbxMeta.recycleBinEnabled` now updates `recycleBinChanged`, and
  changing `historyMaxItems` or `historyMaxSize` now updates
  `settingsChanged`, so `KdbxMeta.merge` propagates these settings to other
  copies of the file.
- `BrowserDbSettings.fromMap` now defaults `defaultPlaceholderHandling` to
  `Disabled`, the same as the constructor.
- `KdbxEntry.browserSettings` now reads the v1 `KPRPC JSON` string when the
  v2 `KPRPC JSON` custom data cannot be read, and only then uses the default
  configuration, in the same order as KeePassRPC. Before, an unreadable v2
  value gave the default configuration even when a readable v1 string existed
  (so, for example, a hidden entry was shown, and editing the entry replaced
  the v1 configuration with the default one).
- `KdbxEntry.browserSettings` now reflects direct changes to `KPRPC JSON` made
  with `setCustomData`, `setString`, `removeString` or `renameKey`. Before, the
  cached configuration was returned until the entry was read from a file
  again, and storing it could overwrite the direct change. These changes
  discard edits made to the cached object that have not been stored with the
  setter. Changes to other strings or custom data do not.
- Use kdbx 4.x by default when creating new files.
- Implemented support for custom icons.
- Implemented file merging/synchronization.
- Fixed threading problem on save: only allow one save at a time for each file.

## 0.4.1

- fix bug saving files with history entries which contain attachments.
- fix bug which would create wrong history entries.

## 0.4.0+1

- Fix UsageCount typo (vs. Usagecount) #1

## 0.4.0

- Upgraded xml package dependency to 4.x

## 0.3.1

- Fixed error handling nil UUIDs in recycle bin.
  Also, only create recycle bin on demand (when deleting items).

## 0.3.0+1

- Minor fixes for kdbx 4.x

## 0.3.0

- Initial support for kdbx 4.x

## 0.2.1

- Throw unsupported exception when trying to read kdbx 4.x files.

## 0.2.0

- Fixed writing of packet index for payload.
- Fixed big endian vs. little endian encoding.
- Compatibility fixes with other kdbx apps.

## 0.1.0

- Support for reading and writing kdbx 2.x files
  (with a master password)


## 0.0.1

- Initial version, created by Stagehand
