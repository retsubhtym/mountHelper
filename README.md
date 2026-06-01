# img-mount-helper

Interactive Bash helper for mounting raw Linux disk images with loop devices and `kpartx`.

## Requirements

Run on Linux as root, or inside a privileged container.

Required commands:

- `losetup`
- `kpartx`
- `dmsetup`
- `mount` / `umount`
- `lsblk`
- `findmnt`
- `fuser`

Optional commands:

- `fzf` for nicer image selection

## Usage

```bash
sudo ./img-mount-helper.sh /path/to/image.raw
```

Or choose an image interactively:

```bash
sudo ./img-mount-helper.sh
```

## Options

Configure with environment variables:

```bash
MOUNT_BASE=/mnt/disk-image   # mount root, default /mnt/disk-image
READONLY=ask                 # ask, 1/ro, or 0/rw
AUTO_SHELL=1                 # open shell after mount
KEEP_MOUNTED=0               # set 1 to leave mount active on exit
FORCE_CLEANUP=0              # set 1 to kill busy processes during cleanup
```

Example:

```bash
sudo READONLY=1 MOUNT_BASE=/tmp/images ./img-mount-helper.sh disk.raw
```

## Cleanup behavior

On exit the script:

1. syncs writes
2. finds mounts both by mount-root prefix and by mapped partition device
3. unmounts nested mounts deepest-first
4. shows busy processes with `fuser -vm` if unmount fails
5. offers to kill busy processes
6. offers lazy unmount as a fallback
7. re-checks for mounted partitions before removing `kpartx` mappings
8. detaches the loop device

If cleanup cannot finish safely, it prints manual cleanup commands instead of tearing down active mappings underneath mounted filesystems.
