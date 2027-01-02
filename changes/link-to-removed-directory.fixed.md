Reading through a link whose target directory was removed, such as `current/f`
with `current` a link to an old release, now answers `ENOENT`, and `fileExists`
answers `False`. Both were refused with `ENOTCAPABLE`, as if the program lacked
the permission. If the directory is made again, the file is read.
