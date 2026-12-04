## preparing 1.0.0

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
