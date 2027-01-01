# fs_host

The file primitives under a second name, for `fs` to call.

This is a support module, written for the library itself and its tests. Programs rarely import it.

A program has no use for this module. `fs` has the same operations with a
typed error, and the primitives themselves are in scope without an import:
`readFileRaw` here is the primitive `readFile`.

## `readFileRaw`

```
readFileRaw : (path : String) -> <FileRead path> Result String String
readFileRaw path
```

Types: [`Result`](core.md#result)

The primitive `readFile`.

[Source of `readFileRaw`](../../stdlib/fs_host.mdk#L8)

## `readFileBytesRaw`

```
readFileBytesRaw : (path : String) -> <FileRead path> Result String (Array Int)
readFileBytesRaw path
```

Types: [`Result`](core.md#result)

The primitive `readFileBytes`.

[Source of `readFileBytesRaw`](../../stdlib/fs_host.mdk#L13)

## `writeFileRaw`

```
writeFileRaw : (path : String) -> String -> <FileWrite path> Result String Unit
writeFileRaw path text
```

Types: [`Result`](core.md#result)

The primitive `writeFile`.

[Source of `writeFileRaw`](../../stdlib/fs_host.mdk#L18)

## `writeFileBytesRaw`

```
writeFileBytesRaw : (path : String) -> Array Int -> <FileWrite path> Result String Unit
writeFileBytesRaw path content
```

Types: [`Result`](core.md#result)

The primitive `writeFileBytes`.

[Source of `writeFileBytesRaw`](../../stdlib/fs_host.mdk#L23)

## `appendFileRaw`

```
appendFileRaw : (path : String) -> String -> <FileWrite path> Result String Unit
appendFileRaw path text
```

Types: [`Result`](core.md#result)

The primitive `appendFile`.

[Source of `appendFileRaw`](../../stdlib/fs_host.mdk#L30)

## `listDirRaw`

```
listDirRaw : (path : String) -> <FileRead path> Result String (List String)
listDirRaw path
```

Types: [`Result`](core.md#result)

The primitive `listDir`.

[Source of `listDirRaw`](../../stdlib/fs_host.mdk#L35)

## `makeDirRaw`

```
makeDirRaw : (path : String) -> <FileWrite path> Result String Unit
makeDirRaw path
```

Types: [`Result`](core.md#result)

The primitive `makeDir`.

[Source of `makeDirRaw`](../../stdlib/fs_host.mdk#L40)

## `removeFileRaw`

```
removeFileRaw : (path : String) -> <FileWrite path> Result String Unit
removeFileRaw path
```

Types: [`Result`](core.md#result)

The primitive `removeFile`.

[Source of `removeFileRaw`](../../stdlib/fs_host.mdk#L45)

## `removeDirRaw`

```
removeDirRaw : (path : String) -> <FileWrite path> Result String Unit
removeDirRaw path
```

Types: [`Result`](core.md#result)

The primitive `removeDir`.

[Source of `removeDirRaw`](../../stdlib/fs_host.mdk#L50)

## `renameRaw`

```
renameRaw : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result String Unit
renameRaw src dst
```

Types: [`Result`](core.md#result)

The primitive `rename`.

[Source of `renameRaw`](../../stdlib/fs_host.mdk#L55)

## `renameLinkRaw`

```
renameLinkRaw : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result String Unit
renameLinkRaw src dst
```

Types: [`Result`](core.md#result)

The primitive `renameLink`.

[Source of `renameLinkRaw`](../../stdlib/fs_host.mdk#L62)

## `canonicalizePathRaw`

```
canonicalizePathRaw : (path : String) -> <FileRead path> Result String String
canonicalizePathRaw path
```

Types: [`Result`](core.md#result)

The primitive `canonicalizePath`.

[Source of `canonicalizePathRaw`](../../stdlib/fs_host.mdk#L69)

## `readLinkRaw`

```
readLinkRaw : (path : String) -> <FileRead path> Result String String
readLinkRaw path
```

Types: [`Result`](core.md#result)

The primitive `readLink`.

[Source of `readLinkRaw`](../../stdlib/fs_host.mdk#L74)

## `createSymlinkRaw`

```
createSymlinkRaw : (target : String) -> (path : String) -> <FileWrite path, FileLink> Result String Unit
createSymlinkRaw target path
```

Types: [`Result`](core.md#result)

The primitive `createSymlink`.

[Source of `createSymlinkRaw`](../../stdlib/fs_host.mdk#L79)

## `fileModeRaw`

```
fileModeRaw : (path : String) -> <FileRead path> Result String Int
fileModeRaw path
```

Types: [`Result`](core.md#result)

The primitive `fileMode`.

[Source of `fileModeRaw`](../../stdlib/fs_host.mdk#L86)

## `setFileModeRaw`

```
setFileModeRaw : (path : String) -> Int -> <FileWrite path> Result String Unit
setFileModeRaw path mode
```

Types: [`Result`](core.md#result)

The primitive `setFileMode`.

[Source of `setFileModeRaw`](../../stdlib/fs_host.mdk#L91)

## `setModifiedTimeRaw`

```
setModifiedTimeRaw : (path : String) -> Float -> <FileWrite path> Result String Unit
setModifiedTimeRaw path seconds
```

Types: [`Result`](core.md#result)

The primitive `setModifiedTime`.

[Source of `setModifiedTimeRaw`](../../stdlib/fs_host.mdk#L96)

## `fsyncRaw`

```
fsyncRaw : (path : String) -> <FileWrite path> Result String Unit
fsyncRaw path
```

Types: [`Result`](core.md#result)

The primitive `fsync`.

[Source of `fsyncRaw`](../../stdlib/fs_host.mdk#L103)

