# ntfs-interix2wsl

Convert legacy NTFS-3G Interix symlinks to the WSL reparse-point format, preserving each link's target. This can help when moving a Wine or Proton prefix from an NTFS-3G setup to a driver that reads WSL symlinks but exposes Interix links as ordinary files.

**Start with a dry run and a backup.** Use NTFS-3G for the conversion itself so that the old entries are visible as symlinks. The tool does not mount, repair, or reformat a volume, and it does not edit raw NTFS structures.

## Requirements

- Linux and Ruby 3.1 or newer, with the standard Fiddle and JSON libraries. Some distributions package parts of Ruby separately. No Bundler or external runtime gems are required.
- NTFS-3G with extended attributes available. For writing, mount it read-write with `special_files=wsl`. The kernel `ntfs3` or `ntfs` driver cannot substitute for NTFS-3G during conversion.
- Read access to the scan directory. Applying changes also requires write permission in that directory and each directory containing a candidate.

## Quick start

Close Steam, Wine, and other processes using the tree. Back up the volume or the relevant directories with a method that preserves the original link representation. Work on a small, backed-up subtree before scanning a whole volume.

```sh
git clone https://github.com/phrippy/ntfs-interix2wsl.git
cd ntfs-interix2wsl

# Preview under NTFS-3G: no writes to the scan tree.
./bin/ntfs-interix2wsl /mnt/ntfs/SteamLibrary/steamapps/compatdata \
  > dry-run.jsonl

# Under NTFS-3G with special_files=wsl, after reviewing the preview:
./bin/ntfs-interix2wsl --apply --journal ./conversion.jsonl \
  /mnt/ntfs/SteamLibrary/steamapps/compatdata

# Recheck: there should be no "would_convert" records.
./bin/ntfs-interix2wsl /mnt/ntfs/SteamLibrary/steamapps/compatdata
```

For a temporary mount, first confirm the volume and make sure it is not already mounted. For example, on a system where `/mnt/ntfs` is an existing, empty mount point:

```sh
lsblk -f
sudo mount -t ntfs-3g -o "uid=$(id -u),gid=$(id -g),special_files=wsl" \
  /dev/YOUR_NTFS_PARTITION /mnt/ntfs
```

Replace the device placeholder with the verified partition. Keep any permission options your setup requires. Do not force a write mount on a volume NTFS-3G considers unsafe or hibernated. See the [NTFS-3G manual](https://github.com/tuxera/ntfs-3g/wiki/Manual) for mounting options.

## What the converter does

1. Checks Linux mount information and reads the [NTFS attribute xattr](https://github.com/tuxera/ntfs-3g/wiki/Using-Extended-Attributes#ntfs-attributes). In apply mode it creates, validates, and removes a disposable WSL symlink before converting anything.
2. Walks the tree without following symlinks or entering nested mounts. Selects only objects reported as symlinks with the NTFS `SYSTEM` flag set and neither the `REPARSE_POINT` flag nor reparse data present. Existing WSL and Windows reparse points, ordinary files, and other special files are skipped.
3. Reads the target without resolving it, so relative paths and dangling links work. Builds a temporary link in the same directory and checks the WSL reparse tag `0xA000001D` and the exact target bytes.
4. Rechecks the source and replaces it using one same-directory `rename()` call. Checks the installed link again before reporting success. Running again skips successfully converted links.

### Journals and interruption

By default, JSON Lines go to stdout; errors that stop the command go to stderr. `--verbose` adds records for skipped symlinks. `--journal PATH` writes to a new file and syncs each record. It refuses to overwrite an existing file. Use a journal **outside the conversion tree**, preferably on a different filesystem. Logs contain paths and link targets, so keep them private if those paths are sensitive.

An `intent` record precedes each replacement. An `intent` without a matching `converted` record means the final state is unknown: inspect that path and rerun a dry run. Check any `.ntfs-interix2wsl-*` entries left behind before manually removing them. A power failure or killed mount process can also interrupt the driver's own rename sequence.

There is no batch transaction or automatic rollback. The [upstream NTFS-3G implementation](https://github.com/tuxera/ntfs-3g/blob/edge/src/ntfs-3g.c) does not promise that its internal rename sequence is atomic. Only the link target is preserved; ownership, ACLs, timestamps, extended attributes, and hard-link identity are not copied. Keep a backup, do not run on an actively modified or untrusted tree, and do not rely on this tool as protection against concurrent writers.

Exit codes: `0` success, `1` unsafe mount or operational error (some earlier links may have converted), `2` bad command-line arguments, `130` interrupted with Ctrl+C.

## Tests

```sh
ruby -Ilib test/test_converter.rb
```

The unit tests use Minitest and simulated NTFS metadata. On a Linux test host with FUSE, `sudo`, `ntfs-3g`, `mkntfs`, and `getfattr`, run the integration test against an automatically created, disposable image:

```sh
./test/integration-ntfs3g.sh
```

The integration test never takes a device path from the caller. It exercises both creation modes and verifies the resulting reparse tag using `getfattr`.

## License

[MIT](LICENSE).
