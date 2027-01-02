# file_mode

Owner-only file permissions and private file writes.

Import it in either form:

```
import file_mode                  -- FileMode.isPrivateMode
import file_mode.{isPrivateMode}  -- isPrivateMode
```

## `ownerOnlyMode`

```
ownerOnlyMode : Int
```

The permission bits of a file only its owner may read or write:
`rw-------`, `0600` as the chmod command spells it.

`writeFilePrivate` writes at this mode, and `isPrivateMode` accepts it.

[Source of `ownerOnlyMode`](../../stdlib/file_mode.mdk#L9)

## `isPrivateMode`

```
isPrivateMode : Int -> Bool
isPrivateMode mode
```

Whether permission bits keep a file to its owner, with no group or
other bit set.

A secret at any wider mode is readable by another account on the same
host, so a program that reads one should refuse it. `fileMode` reads a
path's bits.

```medaka
> isPrivateMode ownerOnlyMode
True
> isPrivateMode 420
False
> isPrivateMode 448
True
```

[Source of `isPrivateMode`](../../stdlib/file_mode.mdk#L26)

## `writeFilePrivate`

```
writeFilePrivate : (path : String) -> String -> <FileWrite path> Result IoError Unit
writeFilePrivate path content
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Writes a string to a file that only its owner may read or write, at
`ownerOnlyMode`.

The contents never exist at a wider mode: an existing file at a wider one
is narrowed before they are written. Use it for a secret.

```medaka
import file_mode.{writeFilePrivate}
import io_error.{IoError}

saveToken : String -> <FileWrite "token.txt"> Result IoError Unit
saveToken token = writeFilePrivate "token.txt" token
```

[Source of `writeFilePrivate`](../../stdlib/file_mode.mdk#L43)

