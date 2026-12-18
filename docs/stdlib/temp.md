# temp

Private temporary files and directories in a caller-selected directory.

`createFileIn` and `createDirIn` create an entry and return its path.
The caller owns the entry and removes it when finished. Use `withFileIn`
to remove a temporary file when a callback returns.

The parent must already exist. A relative parent produces a relative
path. Later operations reopen the entry by name, so use a parent where
other users cannot rename your entries. Names come from operating-system
entropy, independently of `setSeed`. As with `osEntropyBytes`, failure
of the entropy source panics. Filesystem errors are returned in `Err`.

## `createFileIn`

```
createFileIn : String -> <Rand, FileWrite> Result IoError String
createFileIn directory
```

Creates an empty file in `directory` and returns its path.
The new file grants at most owner read and write permissions (`0600`).
If a candidate name already exists, another name is tried without
modifying the existing entry. The caller is responsible for removal.

```medaka
> map removeFile (createFileIn ".")
Ok (Ok ())
```

## `createDirIn`

```
createDirIn : String -> <Rand, FileWrite> Result IoError String
createDirIn directory
```

Creates an empty directory in `directory` and returns its path.
The new directory grants at most owner read, write, and search permissions
(`0700`). The caller removes its contents and then the directory.

```medaka
> map removeDir (createDirIn ".")
Ok (Ok ())
```

## `withFileIn`

```
withFileIn : String -> (String -> <e> Result IoError a) -> <Rand, FileWrite | e> Result IoError a
withFileIn directory body
```

Creates a private temporary file, passes its path to `body`, and removes
it when `body` returns. Leave the file at that path for cleanup.
A callback error takes precedence over a removal error. If the callback
succeeds and removal fails, the result is the removal error.

```medaka
> withFileIn "." (path => Ok (fileExists path))
Ok True
```

