# mut_bytes

A mutable string of bytes, fixed at its allocated length.

Import it in either form:

```
import mut_bytes                         -- MutBytes.setInPlace
import mut_bytes.{MutBytes, setInPlace}  -- setInPlace
```

`MutBytes` is the mutable sibling of `bytes.Bytes` and the way to build a
byte string a byte at a time. `make` allocates `n` zero bytes,
`setInPlace` writes one, `fillInPlace` writes them all, `blitInPlace`
copies a run from one into another, and `freeze` hands back an immutable
`Bytes`. `thaw` goes the other way. Both `freeze` and `thaw` copy, so
neither result shares storage with its source.

`length` is the byte count, `get` reads one byte as an `Option`, and
`mb[i]` is the panicking form. A byte is a `U8`, as in `Bytes`, so a
write cannot be out of range; every write checks its index.

`length` is also a prelude name, and `make`, `get`, `setInPlace`,
`fillInPlace` and `blitInPlace` are also exported by `array`. Import the
module qualified, as `import mut_bytes as MB`, in a file that also imports
`array`.

## `MutBytes`

```
newtype MutBytes = MutBytes ByteBlock
```

The mutable byte-string type.

The constructor is private. Build a value with `make` or `thaw`, and read
it back as a `Bytes` with `freeze`.

```medaka
> length (make 3)
3
```

Instances: [`Index`](#index-mutbytes-int-u8), [`Debug`](#debug-mutbytes)

[Source of `MutBytes`](../../stdlib/mut_bytes.mdk#L41)

## Allocation

### `make`

```
make : Int -> MutBytes
make n
```

A mutable byte string of `n` zero bytes.

Panics when `n` is negative.

```medaka
> get 2 (make 3) |> option (-1) U8.toInt
0
```

[Source of `make`](../../stdlib/mut_bytes.mdk#L51)

## Reading

### `length`

```
length : MutBytes -> Int
```

The number of bytes in the buffer, fixed when it was allocated.

```medaka
> length (make 4)
4
```

[Source of `length`](../../stdlib/mut_bytes.mdk#L65)

### `get`

```
get : Int -> MutBytes -> Option U8
get i _
```

Types: [`Option`](core.md#option)

The byte at index `i`, or `None` when `i` is out of range.

`mb[i]` is the panicking form: on the same out-of-range index, `get`
answers `None` where `mb[i]` raises an index error.

```medaka
> get 1 (make 2) |> option (-1) U8.toInt
0
> get 2 (make 2)
None
> get (-1) (make 2)
None
```

[Source of `get`](../../stdlib/mut_bytes.mdk#L80)

## Writing

### `setInPlace`

```
setInPlace : Int -> U8 -> MutBytes -> Unit
setInPlace i v _
```

Replaces the byte at index `i` with `v`.

Panics when `i` is out of range.

```medaka
> let mb = make 2 in let _ = setInPlace 0 65 mb in get 0 mb |> option (-1) U8.toInt
65
```

[Source of `setInPlace`](../../stdlib/mut_bytes.mdk#L110)

### `fillInPlace`

```
fillInPlace : U8 -> MutBytes -> Unit
fillInPlace v _
```

Replaces every byte with `v`.

```medaka
> let mb = make 3 in let _ = fillInPlace 7 mb in debug mb
"MutBytes \"070707\""
```

[Source of `fillInPlace`](../../stdlib/mut_bytes.mdk#L122)

### `blitInPlace`

```
blitInPlace : MutBytes -> Int -> MutBytes -> Int -> Int -> Unit
blitInPlace _ srcOff _ dstOff len
```

Copies `len` bytes from the first buffer, starting at `srcOff`, into the
second, starting at `dstOff`.

Panics when any argument is negative or the copy would run past the end
of either byte string.

The two buffers may be the same `MutBytes` and the two runs may overlap.
Every source byte is read as it was before any byte was written.

```medaka
> let src = make 2 in let _ = fillInPlace 9 src in let dst = make 4 in let _ = blitInPlace src 0 dst 1 2 in debug dst
"MutBytes \"00090900\""
> let mb = make 4 in let _ = setInPlace 0 1 mb in let _ = setInPlace 1 2 mb in let _ = blitInPlace mb 0 mb 1 2 in debug mb
"MutBytes \"01010200\""
```

[Source of `blitInPlace`](../../stdlib/mut_bytes.mdk#L149)

## Crossing to `Bytes`

### `freeze`

```
freeze : MutBytes -> Bytes
```

Types: [`Bytes`](bytes.md#bytes-1)

The bytes of the buffer as an immutable `Bytes`.

The result is a copy, so a write to the buffer afterwards does not reach it.

```medaka
> let mb = make 2 in let _ = setInPlace 1 9 mb in toArray (freeze mb)
[|0, 9|]
> let m = make 1 in let b = freeze m in let _ = setInPlace 0 7 m in toArray b
[|0|]
```

[Source of `freeze`](../../stdlib/mut_bytes.mdk#L175)

### `thaw`

```
thaw : Bytes -> MutBytes
thaw b
```

Types: [`Bytes`](bytes.md#bytes-1)

A mutable copy of `b`.

A write to the result does not reach `b`.

```medaka
> let b = encodeUtf8 "hi" in let mb = thaw b in let _ = setInPlace 0 65 mb in (toArray b, toArray (freeze mb))
([|104, 105|], [|65, 105|])
```

[Source of `thaw`](../../stdlib/mut_bytes.mdk#L186)

## Runtime interop

### `adoptByteBlockUnsafe`

```
adoptByteBlockUnsafe : ByteBlock -> MutBytes
adoptByteBlockUnsafe bb
```

The mutable byte string holding `bb` itself, with no copy.

The byte string and `bb` share storage, so a write through either is seen
by the other. The whole block becomes the byte string.

```medaka
> let bb = byteBlockFromString "hi" in let mb = adoptByteBlockUnsafe bb in let _ = setInPlace 0 72 mb in byteBlockGetUnsafe 0 bb
72
```

[Source of `adoptByteBlockUnsafe`](../../stdlib/mut_bytes.mdk#L209)

### `lendByteBlockUnsafe`

```
lendByteBlockUnsafe : MutBytes -> ByteBlock
```

The block the buffer is built on, with no copy.

The counterpart of `adoptByteBlockUnsafe`, for a caller that reads the
bytes in place without paying for `freeze`'s copy. A write to the block
changes the buffer, and a later write to the buffer changes what the block
holds, so read it before the buffer is written again.

```medaka
> byteBlockLength (lendByteBlockUnsafe (make 5))
5
```

[Source of `lendByteBlockUnsafe`](../../stdlib/mut_bytes.mdk#L222)

## Instances

### `Index MutBytes Int U8`

```
impl Index MutBytes Int U8
```

Types: [`Index`](core.md#index)

`mb[i]` reads the byte at `i` in `O(1)`.

Panics with an index error when `i` is out of range; `get` is the
`Option`-returning form.

```medaka
> let mb = make 3 in let _ = setInPlace 1 8 mb in mb[1]
8
```

[Source of `Index MutBytes Int U8`](../../stdlib/mut_bytes.mdk#L95)

### `Debug MutBytes`

```
impl Debug MutBytes
```

Types: [`Debug`](core.md#debug)

Renders as `MutBytes "<hex>"`, in the lowercase hex form `Debug Bytes`
uses, from the buffer's current contents.

```medaka
> debug (make 0)
"MutBytes \"\""
> let mb = make 2 in let _ = setInPlace 0 255 mb in debug mb
"MutBytes \"ff00\""
```

[Source of `Debug MutBytes`](../../stdlib/mut_bytes.mdk#L233)

