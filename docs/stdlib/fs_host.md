# fs_host

The file primitives under a second name, for `fs` to call.

`fs` defines `readFile`, `writeFile` and the rest with a typed error, so
inside `fs` those names are its own and the primitives cannot be written.
Each function here is the primitive, with its `Result String`. A program
calls `fs`, or the primitive by its own name.

## `readFileRaw`

```
readFileRaw : (path : String) -> <FileRead path> Result String String
readFileRaw path
```

The primitive `readFile`.

## `readFileBytesRaw`

```
readFileBytesRaw : (path : String) -> <FileRead path> Result String (Array Int)
readFileBytesRaw path
```

The primitive `readFileBytes`.

## `writeFileRaw`

```
writeFileRaw : (path : String) -> String -> <FileWrite path> Result String Unit
writeFileRaw path text
```

The primitive `writeFile`.

## `writeFileBytesRaw`

```
writeFileBytesRaw : (path : String) -> Array Int -> <FileWrite path> Result String Unit
writeFileBytesRaw path content
```

The primitive `writeFileBytes`.

## `appendFileRaw`

```
appendFileRaw : (path : String) -> String -> <FileWrite path> Result String Unit
appendFileRaw path text
```

The primitive `appendFile`.

## `listDirRaw`

```
listDirRaw : (path : String) -> <FileRead path> Result String (List String)
listDirRaw path
```

The primitive `listDir`.

## `makeDirRaw`

```
makeDirRaw : (path : String) -> <FileWrite path> Result String Unit
makeDirRaw path
```

The primitive `makeDir`.

## `removeFileRaw`

```
removeFileRaw : (path : String) -> <FileWrite path> Result String Unit
removeFileRaw path
```

The primitive `removeFile`.

## `removeDirRaw`

```
removeDirRaw : (path : String) -> <FileWrite path> Result String Unit
removeDirRaw path
```

The primitive `removeDir`.

## `renameRaw`

```
renameRaw : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result String Unit
renameRaw src dst
```

The primitive `rename`.

## `renameLinkRaw`

```
renameLinkRaw : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result String Unit
renameLinkRaw src dst
```

The primitive `renameLink`.

## `canonicalizePathRaw`

```
canonicalizePathRaw : (path : String) -> <FileRead path> Result String String
canonicalizePathRaw path
```

The primitive `canonicalizePath`.

## `readLinkRaw`

```
readLinkRaw : (path : String) -> <FileRead path> Result String String
readLinkRaw path
```

The primitive `readLink`.

## `createSymlinkRaw`

```
createSymlinkRaw : (target : String) -> (path : String) -> <FileWrite path, FileLink> Result String Unit
createSymlinkRaw target path
```

The primitive `createSymlink`.

## `fileModeRaw`

```
fileModeRaw : (path : String) -> <FileRead path> Result String Int
fileModeRaw path
```

The primitive `fileMode`.

## `setFileModeRaw`

```
setFileModeRaw : (path : String) -> Int -> <FileWrite path> Result String Unit
setFileModeRaw path mode
```

The primitive `setFileMode`.

## `setModifiedTimeRaw`

```
setModifiedTimeRaw : (path : String) -> Float -> <FileWrite path> Result String Unit
setModifiedTimeRaw path seconds
```

The primitive `setModifiedTime`.

## `fsyncRaw`

```
fsyncRaw : (path : String) -> <FileWrite path> Result String Unit
fsyncRaw path
```

The primitive `fsync`.

