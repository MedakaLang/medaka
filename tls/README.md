# tls/

The codec of a future TLS 1.3 client written in Medaka: it reads and writes
the wire structures a client exchanges before record protection. It judges
the syntax of what it reads and the rules one message alone carries, and an
input it refuses gets a typed, offset-carrying error that names the alert
RFC 8446 § 6 prescribes; what it does not judge is in "What is not claimed".
It is a separate project, outside the stdlib. The
design, and the reasons for each decision, are in
[docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md); the sibling projects
are [xcrypto/](../xcrypto/README.md) (the primitives) and
[x509/](../x509/README.md) (the DER reader).

## Status: the codec half

`tls/lib/` reads and writes the presentation language of RFC 8446 § 3, the
record framing of § 5, the handshake framing and reassembly of § 4 and § 5.1,
the extension block of § 4.2 and the typed bodies of the extensions a client
sends or reads, and the handshake messages of § 4 as one sum type. It
decides what a message says by itself and nothing that depends on the state
of a handshake: no record is decrypted, no key is derived, no transcript is
hashed, and no message is compared with what was offered. Those are the later
parts of the design's phase 4 ("What is not claimed").

Nothing here is a security claim. Every byte the codec reads is sent in the
clear or is the peer's handshake, and no claim of constant time is made for
anything in `tls/` (see "What is not claimed").

None of the tests below is enrolled in a CI gate: `tls/` has no row in
`test/gates.toml` and no preflight mapping, so nothing runs them unless you do.
Each test file prints its own count with `medaka test <file>`, and this README
states none that command gives. The counts it does write are the census of
the vendored RFC 8448 text ("The vendored RFCs"), which `testkit/rfc8448.mdk`
types once and `rfc8448_test.mdk` compares with the loader, and the counts of
rows a control turned red, which belong to that control's run.

## Claims

One row per claim a test holds. The test is where it is checked: the quoted
words are a substring of a test's title, which is what `--filter` takes. The
control is a change made to a copy of the code that turns the test red, on the
named input, with the failure text seen. A claim with no row below is not made:
the rows that pass and have no control, and the parts of a claim that no
control holds, are in "What is not claimed". A claim marked "held in part" has
its unheld part there.

Status says how the control was last observed. "Re-run on this tree" means it
was applied to the tree this README describes and the failure text quoted is
that run's. "Seen red when added" means it was applied when its test was
written, against an earlier version of the test, and has not been run on this
tree: for those rows the control is a past observation, its text and any
count in it (rows red, tests failed) are of that day, and the row claims only
that the test passes now.

The prefix of a label is what it is a control of:

- `W-M<n>`: `lib/wire.mdk`, graded by `wire_test.mdk`; `CE-M<n>`:
  `lib/codec_error.mdk` and `lib/alert.mdk`, graded by `codec_error_test.mdk`,
  `alert_test.mdk` and `codepoints_test.mdk`;
- `R-M<n>`: `lib/record.mdk`, graded by `record_test.mdk`; `H-M<n>`:
  `lib/handshake.mdk`, graded by `handshake_test.mdk`;
- `E-M<n>` and `E-U1`: `lib/extensions.mdk`, graded by `extensions_test.mdk`,
  and on the vendored data by `messages_test.mdk`; `C-M<n>`: the code points
  of `lib/messages.mdk`, graded by `codepoints_test.mdk`;
- `M-M<n>`: `lib/messages.mdk` (and, for `M-M17`, the writer bound of `frameBytes` in
  `lib/handshake.mdk`), graded by `messages_test.mdk`;
- `K-M<n>`: `testkit/codec.mdk`, graded by `codec_test.mdk`;
- `V-M<n>`: the test kit, graded by `vector_provenance_test.mdk` (`V-M1`),
  `rfc8448_test.mdk` (`V-M2`, `V-M3`), `rfc8446_test.mdk` (`V-M4`, `V-M5`) and
  `build_test.mdk` (`V-M6`);
- `B-M<n>`: the boundary test (`tls/test/boundary_test.mdk`).

A number after a prefix is only a name in this ledger. A label with a letter
after the number (`W-M1a`, `R-M10b`) is one of several changes made for the
same control. Where a row names a time, a ratio or seconds, it was measured
once on a shared box and no test holds the figure; the scaling tests hold the
bound of 10 times between two sizes 4 times apart and nothing else; none
holds a growth class.

### `lib/alert.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C1 | `descriptionOf (descriptionCode d)` is `d` for each of the 27 named descriptions, and every byte read as a description writes back as itself. | `tls/test/alert_test.mdk`: "every named description reads back from its code"; "every byte read as a description writes back as itself" | CE-M2: `descriptionCode DecodeError = 51`. `decode_error: expected DecodeError but got DecryptError`; `50: expected 50 but got 51`. | held; re-run on this tree |
| C2 | Each of the 27 descriptions is a whole `name(code)` token of RFC 8446 Appendix B, by its name and its code. | `tls/test/codepoints_test.mdk`: "alert: each description is a whole token of Appendix B" | CE-M2: the same change. `decode_error: expected Some "decode_error(51)" but got None`. | held; re-run on this tree |

### `lib/codec_error.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C3 | `alertOf` gives `illegal_parameter` for `Duplicate`. | `tls/test/codec_error_test.mdk`: "alertOf maps each class to the alert" | CE-M1: `alertOf (Duplicate _ _ _) = DecodeError`. `byte 8: a second extension type 43: expected IllegalParameter but got DecodeError`. | held; re-run on this tree |

### `lib/wire.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C4 | `uint8`, `uint16`, `uint24` and `uint32` read big-endian (held in part: the control changes `uint24` only). | `tls/test/wire_test.mdk`: "uint8, uint16, uint24 and uint32 read big-endian" | W-M8: `uint24` little-endian, on `01 02 03`. `expected Ok (66051, 3, 0) but got Ok (197121, 3, 0)`. | held in part; seen red when added |
| C5 | A vector's length prefix is as wide as the ceiling needs (held in part: the width fixed at 2). | `tls/test/wire_test.mdk`: "prefixWidth is the bytes that hold the ceiling"; "a vector <0..32> takes a one-byte length" | W-M1a: `prefixWidth bounds = 2`, on Bounds 0..32 with `20` + 32. `expected Ok (...) but got Err (LengthOutOfRange 0 "v" 8193 0 32)`. | held in part; seen red when added |
| C6 | A vector whose length is above its ceiling is `LengthOutOfRange`. | `tls/test/wire_test.mdk`: "a vector <0..32> takes a one-byte length from 0 to 32 and refuses one past the ceiling" | W-M2: the ceiling not checked, Bounds 0..32 on `21` + 33. `21 + 33: expected Err (LengthOutOfRange 0 "v" 33 0 32) but got Ok (Seen (Bytes "01080f...e1") 34 0)`. | held; re-run on this tree |
| C7 | A vector whose length is below its floor is `LengthOutOfRange`. | `tls/test/wire_test.mdk`: "a vector <2..2^16-2> takes a two-byte length and refuses one below the floor" | W-M3: the floor not checked, Bounds 2..2^16-2 on `00 00`. `00 00: expected Err (LengthOutOfRange 0 "v" 0 2 65534) but got Ok (Bytes "", 2, 0)`. | held; seen red when added |
| C8 | A vector whose length is not a multiple of its element size is `PartialElement`. | `tls/test/wire_test.mdk`: "a vector of uint16 elements takes whole elements" | W-M4: the element size not checked, on `00 03 13 01 13`. `expected Err (PartialElement 0 "cipher_suites" 3 2) but got Ok ([275], 5, 0)`. | held; seen red when added |
| C9 | A vector's length is checked against its enclosing window, and every offset is into the original input. | `tls/test/wire_test.mdk`: "a vector inside a vector inside a vector is truncated at its parent's window" | W-M5: checked against the input, on `0c 06 07` + 10. `expected Err (Truncated 2 "inner" 8 6) but got Ok (3, Bytes "01020304050607", 10, -2)`. W-M9: offsets relative to the window, same input: `got Err (Truncated 0 "inner" 8 6)`. | held; seen red when added |
| C10 | `finish` refuses a byte left in the window, at that byte. | `tls/test/wire_test.mdk`: "finish takes an empty window and refuses one with a byte left" | W-M7: `finish` a no-op, on `05 00` after a `uint8`. `member 2 of 2: 05 00 after a uint8: expected Err (TrailingBytes 1 "s") but got Ok ()`. | held; re-run on this tree |
| C11 | A number writer refuses a value its field cannot hold and never wraps it; a vector writer refuses a length past its ceiling (held in part: the number control is `uint8Bytes` only; `uint16Bytes`, `uint24Bytes` and `uint32Bytes` have none). | `tls/test/wire_test.mdk`: "the number writers refuse a value their field cannot hold"; "vectorBytes refuses a length one past a two-byte ceiling" | W-M11: `uint8Bytes 256` writing `00`: `expected Err (Unencodable 0 "n" 256 "a uint8 holds 0 to 255") but got Ok (Bytes "00")`. W-M6: the prefix the length modulo 2^16, Bounds 0..2^16-1 with 65536 bytes: `expected Err (Unencodable 0 "v" 65536 ...) but got Ok (65538, ...)`. | held in part; seen red when added |
| C12 | What `vectorBytes` and the number writers write, the readers read back (held in part: the control fixes the prefix width at 2, and no control is named for the other widths). | `tls/test/wire_test.mdk`: "reading what vectorBytes wrote gives the contents back"; "reading what the number and uint16 vector writers wrote gives the value back" | W-M1a (above) turned these two tests red too when added; their failure text was not kept. | held in part; seen red when added |
| C13 | Reading a 2^15-element `uint16` vector, and 2^15 `uint16` reads one at a time from one window, takes under 10 times as long as at a quarter of the size. | `tls/test/wire_test.mdk`: "scaling: a 2^15-element uint16 vector is read in linear time"; "scaling: 2^15 uint16s read one at a time from a window are read in linear time" | W-M10a: `number` returns a copy of the rest, 34.0x against 3.9x on the one-at-a-time row. W-M10b: the elements read each from a copy of the rest, 14.4x against 4.0x on the uint16 vector row. | held; seen red when added |
| C14 | A step of `readEach` or `readItems` that consumes no byte is refused, so the loop ends (held in part: the refusal's offset, its `UnusableField` class and its field name `readItems`, and the one-item-per-step reading, have no control). | `tls/test/wire_test.mdk`: "readEach reads one item per step until the window is used up" | W-M12: the progress check replaced by `if False`, on `readEach (fixed "e" 0)` over `01 02 03`: the test does not return. `timeout 30` exits 124 with no output (under a 6 GB address-space limit). No FAIL line exists to show: the control shows only that without the check the test does not end. | held in part; re-run on this tree |

### The vendored RFCs and their ledger

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C15 | Both RFCs are vendored whole and equal their ledger rows, and a byte changed in a copy is found. | `tls/test/vector_provenance_test.mdk`: "real tree: every vendored file is its ledger row"; "control (a): one byte changed in the copy of rfc8448.txt" | V-M1: one bit of byte 1000 of `tls/test/vectors/rfc8448.txt` flipped. `rfc8448.txt: sha256 is 8c585128..., the ledger says 6564d137...`; `control (a) ...: expected 1 but got 0` (the copy-flip made a no-op). | held; re-run on this tree |

### `testkit/rfc8448.mdk`, the RFC 8448 loader

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C16 | The loader reads every labelled block of RFC 8448 with as many bytes as the block states. | `tls/testkit/rfc8448_test.mdk`: "every labelled block holds as many bytes as it states" | V-M2: `Furniture => closeOpen scan` (a page footer ends a block). `member 3 of 3: expected 0 but got 13`. | held; re-run on this tree |
| C17 | A block that runs across a page footer and header is read whole. | `tls/testkit/rfc8448_test.mdk`: "a block runs across a page footer and header"; "the 657-octet server payload and the 679-octet record that page 9 breaks" | V-M2 (above): the 679-octet `complete record` of the first trace's server flight is the block page 9 splits. `member 3 of 5: expected [679] but got [264]`; the constructed row `expected Ok [Block { section = 3, ... stated = 6, content = Bytes "010203040506" }, ...`. | held; re-run on this tree |
| C18 | Each complete record's length field is its bytes after the header, for every record. | `tls/testkit/rfc8448_test.mdk`: "each complete record's length field is its bytes after the header" | V-M2: `member 3 of 3: expected 41 but got 34`. | held; re-run on this tree |
| C19 | A plaintext record's fragment is its payload; a protected record's length is its payload plus 17; a payload pairs with the complete record right after it. | `tls/testkit/rfc8448_test.mdk`: "plaintext records carry their payload, protected ones the payload and 17"; "a payload is paired with the complete record right after it" | V-M3: each payload paired with the next record's complete record. `member 3 of 6: expected 14 but got 0`; `expected [Bytes "010203040506"] but got [Bytes "0909"]`. | held; seen red when added |

### `testkit/rfc8446.mdk`, the code-point check

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C20 | The code-point check finds a name and value as a whole token (decimal, or `0x` and four hex digits in either case) and refuses a prefix of the value, a longer name and another value. | `tls/testkit/rfc8446_test.mdk`: "a name and a value are found as a whole token"; "a different value, a prefix of the value, or a longer name is not the token" | V-M4: the token without its closing parenthesis. `a prefix of the value: padding(2 against padding(21): expected None but got Some "padding(2"`; `decimal: expected Some "decode_error(50)" but got Some "decode_error(50"`. | held; re-run on this tree |
| C21 | Only the text of Appendix B is searched (held in part: see below). | `tls/testkit/rfc8446_test.mdk`: "Appendix B is the text between its heading"; "the examples blue(5) and apple(0) of the RFC's body are in its text and not in Appendix B" | V-M5: `appendixB text = Ok text` (the whole RFC). `blue(5) in Appendix B: expected False but got True`. | held in part; seen red when added |

### `testkit/build.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C22 | The builder writes a number big-endian in the width asked, and a vector's prefix is its own declared length. | `tls/testkit/build_test.mdk`: "a number is its big-endian bytes"; "a vector's prefix is its own length, in the width asked for" | V-M6: a two-byte prefix where three are asked. `3 bytes, 2 bytes: expected Bytes "0000020708" but got Bytes "00020708"`. | held; re-run on this tree |
| C23 | The builder rebuilds the first trace's ServerHello, the five Certificates and the 39 whole message blocks byte for byte (held in part: not the 41 records). | `tls/testkit/build_test.mdk`: "the first trace's ServerHello is rebuilt from its decoded fields"; "the Certificate messages are rebuilt from their entries"; "the whole message blocks are rebuilt from their type and body" | V-M6, from single-row runs: `expected Bytes "0200005603 03a6af..." but got Bytes "0200560303a6af..."`; the 41-record row stays green under V-M6. | held in part; seen red when added |

### `testkit/codec.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C24 | The refusal helpers keep the offset, field and value of a writer's refusal and drop its text, and return an error of another class unchanged. | `tls/testkit/codec_test.mdk`: "unencodable keeps the offset, field and value of a writer's refusal" | K-M1: a helper that also turns a `Truncated` into a refusal: `another class of error is returned as it is: expected Err (Truncated 0 "random" 32 0) but got Err (Unencodable 0 "random" 0 "")`. | held; seen red when added |

### `lib/record.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C25 | `nextRecord` returns the window after the record it read, starting where the record ends. | `tls/test/record_test.mdk`: "a record is its header and its fragment, and the window after it starts where it ends"; "2^18 one-byte application_data records" | R-M9: the rest returned as a copy. `16 03 03 00 02 aa bb: ... got Ok (Some (Record {...}, 0, 0))` (rest offset 0, expected 7); the scaling row 18.5x against 3.7x. | held; seen red when added |
| C26 | No record is whole before its last byte, and none is judged before its five header bytes are there. | `tls/test/record_test.mdk`: "no record is whole until its header and its fragment are all there"; "a record cut at every offset is not whole until its last byte" | R-M8: a partial body reported as an error. `the header, no fragment: expected Ok None but got Err (Truncated 0 "fragment" 2 0)`; a partial header: `empty: expected Ok None but got Err (Truncated 0 "header" 5 0)`. | held; seen red when added |
| C27 | An unassigned content type is `UnknownContentType` as soon as the header shows it. | `tls/test/record_test.mdk`: "an unassigned content type is refused as soon as the five header bytes show it" | R-M4: every type accepted, on `18 03 03 00 01 00` (24). `expected Err (UnknownContentType 0 "content_type" 24) but got Ok (Some (Record { contentType = ApplicationData ...`. | held; seen red when added |
| C28 | The fragment limit is 2^14 for handshake, alert and change_cipher_spec and 2^14 + 256 for application_data, refused from the header alone. | `tls/test/record_test.mdk`: "the plaintext limit is 2^14"; "the ciphertext limit is 2^14 + 256"; "records at the limits are read whole" | R-M1a: 2^14 for type 23, on `17 03 03 41 00` + 16640: `got Err (RecordTooLong 3 "length" 16640 16384)`. R-M1b: 2^14 + 256 for type 22, on `16 03 03 40 01` + 16385. R-M2: overflow seen only with the body, on `17 03 03 41 01` alone: `expected Err (RecordTooLong ...) but got Ok None`. | held; seen red when added |
| C29 | A zero-length handshake or alert record is `EmptyRecord`, and `recordBytes` writes none; other types read empty (held in part: the control accepts a zero-length handshake only; the alert case and the reading of other types have none). | `tls/test/record_test.mdk`: "a zero-length handshake or alert record is refused"; "recordBytes refuses a version outside 0 to 65535 and an empty handshake or alert fragment" | R-M5: a zero-length handshake accepted, on `16 03 03 00 00`. `expected Err (EmptyRecord 3 "length" 22) but got Ok (Some (Seen (Record { contentType = Handshake, ... fragment = Bytes "" }) 5 0))`; the writer: `an empty handshake fragment: expected Err (Unencodable 3 "length" 0 "") but got Ok (Bytes "1603030000")`. | held in part; re-run on this tree |
| C30 | `legacy_record_version` is read and kept, never judged; `recordBytes` writes the version it is given. | `tls/test/record_test.mdk`: "legacy_record_version is read and kept, never judged"; "the plaintext records are written back byte for byte by recordBytes" | R-M3: version 0x0301 judged, on `16 03 01 00 01 01`: `got Err (ForbiddenValue 1 "legacy_record_version" 769 "x")`. R-M11: the writer fixing 0x0303: `expected Ok (Bytes "1603010001aa") but got Ok (Bytes "1603030001aa")`. | held; seen red when added |
| C31 | The 14 plaintext RFC 8448 records are written back byte for byte, each with its own version. | `tls/test/record_test.mdk`: "the plaintext records are written back byte for byte by recordBytes" | R-M11 (above), on the first 0x0301 record of the vendored data. | held; seen red when added |
| C32 | `fragments` cuts at 2^14 and gives no piece for no input. | `tls/test/record_test.mdk`: "fragments cuts a payload into pieces of at most 2^14 bytes" | R-M10a: pieces of 2^14 + 1: `2^14 + 1 bytes: expected [16384, 1] but got [16385]`. R-M10b: an extra empty piece at 2^14, from a single-row copy: `2^14 bytes: expected [16384] but got [16384, 0]`. | held; seen red when added |
| C33 | An alert payload is exactly two bytes. | `tls/test/record_test.mdk`: "an alert payload of other than two bytes is refused" | R-M7: more than two bytes read as the first alert, on `01 00 01 00`: `expected Err (TrailingBytes 2 "alert") but got Ok (Alert { level = Warning, description = CloseNotify })`. | held; seen red when added |
| C34 | A change_cipher_spec payload is exactly `01`. | `tls/test/record_test.mdk`: "a change_cipher_spec payload is exactly 01" | R-M6: any payload accepted, on `02`: `expected Err (BadChangeCipherSpec 0 "change_cipher_spec" 1) but got Ok ()`. | held; seen red when added |

### `lib/handshake.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C35 | A header whose type is not one of the ten of Appendix B.3 (`message_hash(254)`, a reserved or unassigned code) is `UnexpectedHandshakeType` when its four bytes are there, also when they arrive in fragments or follow a popped message (held in part: the controls are `message_hash(254)`, the split header and reserved 3; a header after a popped message and an unassigned code have none). | `tls/test/handshake_test.mdk`: "a header whose type is not one of the ten, or whose length is over its bound"; "a header split over three fragments is judged when its fourth byte arrives"; "a header that follows a popped message is judged when it comes to the front" | H-M4: `message_hash` accepted from the wire. `fe 00 00 20 (message_hash, never on the wire): expected Err (UnexpectedHandshakeType 0 "msg_type" 254) but got Ok False`; `fe 00 00 20 split 1 + 1 + 2: refused with the last fragment: expected Err ... but got Ok False`. H-M4c (reserved 3 accepted): `03 00 00 00`. | held in part; re-run on this tree |
| C36 | A message over its bound is `MessageTooLarge` once its header is whole: 2^16 bytes of body, 2^18 for a Certificate. | `tls/test/handshake_test.mdk`: "the bound of each type is 2^16, and 2^18 for Certificate"; "a Certificate of 2^18 bytes and an EncryptedExtensions of 2^16 are read whole" | H-M2: judged after the body, on `01 ff ff ff`: `expected Err (MessageTooLarge 1 "length" 16777215 65536) but got Ok False`. H-M3a: 2^16 for every type, on `0b 04 00 00` + 2^18. H-M3b: 2^18 for every type, on `08 01 00 01`. H-M9: a 16-bit length, on `0b 04 00 00` + 2^18. | held; seen red when added |
| C37 | A message is reassembled to the same type, body and encoding however its bytes were split; the encoding is the header and the body. | `tls/test/handshake_test.mdk`: "a message is whole when its last byte arrives, however the bytes were split"; "each payload fed one byte at a time gives the same messages"; "through a joiner, each frame's encoding is its message block's bytes" | H-M1: only messages whole in one fragment: `the header, then the body: expected Ok ([(20, Bytes "0102", ...)], True) but got Ok ([], False)`. H-M7: the encoding the body only: `client_hello: expected Ok ([(1, Bytes "070809", Bytes "01000003070809")], True) but got Ok ([(1, Bytes "070809", Bytes "070809")], True)`. | held; seen red when added |
| C38 | `isAligned` is true only when no byte is buffered. | `tls/test/handshake_test.mdk`: "isAligned is true only when no byte is buffered" | H-M8: true with 1 to 3 header bytes buffered: `one header byte: expected Ok False but got Ok True`. | held; seen red when added |
| C39 | Reassembly takes under 10 times as long at 4 times the size: a 2^18-byte message in one-byte fragments, and 2^16 four-byte messages in one fragment popped to the end. | `tls/test/handshake_test.mdk`: "scaling: a message of 2^18 bytes in one-byte fragments is joined in linear time"; "scaling: 2^16 messages of four bytes in one fragment are popped to the end in linear time" | H-M5: the whole buffer copied per push, 21.8x against 3.4x. H-M6: the remainder copied per pop, 17.0x against 4.2x. | held; seen red when added |

### `lib/extensions.mdk` and its code points

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C40 | A second extension of one type in a block is `Duplicate` at the second. | `tls/test/extensions_test.mdk`: "two extensions of one type are refused at the second" | E-M1: the duplicate check removed, on two extensions of type 43. `43 and 43 (same data): expected Err (Duplicate 8 "extension_type" 43) but got Ok (Seen [Extension { extensionType = 43, ...`. | held; re-run on this tree |
| C41 | A block of 2^14 distinct extensions takes under 10 times as long to read as one of 2^12; the duplicate check is a `Set` lookup. | `tls/test/extensions_test.mdk`: "scaling: a block of 2^14 distinct extensions is read in linear time" | E-M2: a `List` searched per extension: 24.8x against 6.0x at 2^12 to 2^14 (`expected 1.1385 < 0.5565`). | held; seen red when added |
| C42 | An extension's data is read inside its block, never into the bytes after it. | `tls/test/extensions_test.mdk`: "an extension's data is read inside the block, never into the bytes after it" | E-M3: checked against the input, on type 43 declaring 5 data bytes with the block ending after the length: `expected Err (Truncated 4 "extension_data" 7 2) but got Ok ([Extension {43, 01080f161d}], 6, 5)`. | held; seen red when added |
| C43 | The block writer refuses a repeated type. | `tls/test/extensions_test.mdk`: "the block writer refuses a repeated type, a block outside its bounds and a field it cannot hold" | E-M8: the writer emitting duplicates, on 43 and 43: `expected Err (8, "extension_type", 43) but got Ok (Bytes "000b002b00020304002b000105")`. | held; seen red when added |
| C44 | `versionsOffered` reads the ClientHello form `02 03 04` and `versionSelected` the ServerHello form `03 04`, each refusing the other's form. | `tls/test/extensions_test.mdk`: "versionsOffered refuses the selected form 03 04"; "versionSelected refuses the offered form 02 03 04"; "versionsOffered reads the ClientHello form"; "versionSelected reads the ServerHello form 03 04" | E-M4: the forms swapped, four named inputs, each red alone: `versionsOffered on 02 03 04: expected Ok [772] but got Err (TrailingBytes 2 "selected_version")`; `versionSelected 03 04: expected Ok 772 but got Err (PartialElement 0 "versions" 3 2)`. On the vendored ServerHellos and the HelloRetryRequest: red (messages_test). | held; seen red when added |
| C45 | A ClientHello key_share refuses a repeated group and an empty key; the HelloRetryRequest form is the group alone. | `tls/test/extensions_test.mdk`: "a ClientHello key_share is read with its entries in order, and refused with a repeated group, an empty key or a cut entry"; "a ServerHello key_share is one entry that fills the body, and a HelloRetryRequest key_share is the group alone" | E-M7, two entries of group 0x001d: `expected Err (Duplicate 7 "group" 29) but got Ok [KeyShareEntry {29, 01}, ...]`. E-M6, `00 1d 00 00`: `expected Err (LengthOutOfRange 4 "key_exchange" 0 1 65535) but got Ok [...]`. E-M5, the HelloRetryRequest read in the ServerHello form, on `00 17`: `expected Ok 23 but got Err (Truncated 2 "key_exchange" 2 0)`. | held; seen red when added |
| C46 | A cookie is at least one byte. | `tls/test/extensions_test.mdk`: "a cookie is read at its floor of one byte and refused when empty" | E-M10: an empty cookie accepted, on `00 00`: `expected Err (LengthOutOfRange 0 "cookie" 0 1 65535) but got Ok (Bytes "")`. | held; seen red when added |
| C47 | A server_name entry of a type other than `host_name(0)` and a second host name are refused. | `tls/test/extensions_test.mdk`: "a ServerNameList of one host name is read, and an entry of another type, a second host name and an empty one are refused" | E-M11: a type-1 entry accepted: `expected Err (2, "name_type", 1) but got Ok [Bytes "61"]`; a second host name accepted: `expected Err (Duplicate 6 "name_type" 0) but got Ok [Bytes "61", Bytes "62"]`. | held; seen red when added |
| C48 | `signatureSchemes` keeps every code point, the four DSA code points of the RFC 8448 ClientHellos included, and names the ceiling 2^16 - 2 in the error of a zero length (held in part: no control holds that a length above 2^16 - 2 is refused; see E-U1). | `tls/test/extensions_test.mdk`: "a signature_algorithms body is read at its floor, in order, with every code point kept" | E-M12: unassigned code points refused, on the four DSA code points: `expected Ok [1026, 1282, 1538, 514] but got Err (ForbiddenValue 0 "scheme" 0 "unassigned")`; on the vendored ClientHellos: red (messages_test). E-U1: the ceiling 65535, on `00 00`: `expected Err (LengthOutOfRange 0 "supported_signature_algorithms" 0 2 65534) but got Err (LengthOutOfRange ... 0 2 65535)`. | held in part; seen red when added |
| C49 | Each of the seven extension types the library names is a whole token of Appendix B, by its name and its code. | `tls/test/codepoints_test.mdk`: "extensions: each extension type is a whole token of Appendix B" | E-M9: `keyShareExtension = 40`. `key_share: expected Some "key_share(40)" but got None`. On the vendored data: the ClientHello key shares, the ServerHello key shares and the HelloRetryRequest red in messages_test (`vendored: each ClientHello's key_share entry is the latest public key ...`). | held; re-run on this tree |

### `lib/messages.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C50 | A ServerHello whose random is SHA-256("HelloRetryRequest") is the `HelloRetryRequestMessage` arm and any other the `ServerHelloMessage` arm; the constant is computed. | `tls/test/messages_test.mdk`: "a ServerHello whose random is SHA-256(HelloRetryRequest) is the HelloRetryRequest arm"; "the HelloRetryRequest is the one ServerHello of section 5 that names the HelloRetryRequest random" | M-M14: the hash of `"HelloRetryRequest "`. `ServerHello: expected 5 but got 6`; `expected Some 1 but got Some 0`. M-M1: the HelloRetryRequest read as a ServerHello (`ServerHello: expected 5 but got 6`). | held; re-run on this tree |
| C51 | The writers keep the two arms disjoint: a ServerHello with the HelloRetryRequest random and a HelloRetryRequest with another random are refused. | `tls/test/messages_test.mdk`: "the writers keep the ServerHello and HelloRetryRequest arms disjoint" | M-M9a: `a HelloRetryRequest with another random: expected Err (6, "random", 32) but got Ok (Bytes "02000034...")`; M-M9b the converse. | held; seen red when added |
| C52 | A ServerHello's `legacy_compression_method` other than 0 is `ForbiddenValue`. | `tls/test/messages_test.mdk`: "a ServerHello with the compression method 01 is refused beside the same ServerHello with 00" | M-M2: accepted, on the section 3 ServerHello with `01`: `expected Err (41, "legacy_compression_method", 1) but got Ok (ServerHelloMessage ...)`. | held; seen red when added |
| C53 | Bounds of Appendix B.3 with erratum 8423: a ClientHello's extension block is at least 7 bytes; a CertificateRequest's at least 2 (erratum 5682 not applied); a session id is at most 32 bytes. | `tls/test/messages_test.mdk`: "a ClientHello's extension block holds 7 bytes at least"; "a CertificateRequest's extension block is 2 bytes at least"; "a ClientHello's session id is 32 bytes at most" | M-M6: floor 8, on a 7-byte block: `expected Ok [...] but got Err (LengthOutOfRange 45 "extensions" 7 8 65535)`. M-M11: floor 0, on an empty block: `expected Err (LengthOutOfRange 5 "extensions" 0 2 65535) but got Ok (CertificateRequestMessage ...)`. M-M5: ceiling 255, on a 33-byte id: `expected Err (LengthOutOfRange 38 "legacy_session_id" 33 0 32) but got Ok (ClientHelloMessage ...)`. | held; seen red when added |
| C54 | A Finished is exactly the hash length the caller gives. | `tls/test/messages_test.mdk`: "Finished is exactly the hash length"; "a Finished is read at hash length 32, refused at 48" | M-M3: length not checked. `hash 48 on 36 bytes: expected Err (Truncated 4 "verify_data" 48 32) but got Ok (FinishedMessage ...)`; with a 31-byte and a 33-byte body, and the vendored Finished messages, red. | held; seen red when added |
| C55 | A KeyUpdate is 0 or 1; any other byte is `ForbiddenValue`. | `tls/test/messages_test.mdk`: "KeyUpdate is one byte, 0 or 1" | M-M4: 2 accepted, on `02`. `member 2 of 2: 02: expected Err (ForbiddenValue 4 "request_update" 2 "") but got Ok (KeyUpdateMessage UpdateRequested)`. | held; re-run on this tree |
| C56 | No byte follows the last field of any message body, for each of the 40 vendored messages. | `tls/test/messages_test.mdk`: "each message with one byte appended inside its body" | M-M8: trailing bytes ignored (every `finish` a no-op). Every vendored row red. | held; seen red when added |
| C57 | A `cert_data` and a NewSessionTicket `ticket` are at least one byte. | `tls/test/messages_test.mdk`: "a Certificate entry's cert_data is 1 byte at least"; "a NewSessionTicket's ticket is 1 byte at least" | M-M7: an empty `cert_data` accepted: `expected Err (LengthOutOfRange 8 "cert_data" 0 1 16777215) but got Ok (CertificateMessage ...)`. M-M12: an empty ticket accepted: `expected Err (LengthOutOfRange 13 "ticket" 0 1 65535) but got Ok (NewSessionTicketMessage ...)`. | held; seen red when added |
| C58 | All 40 vendored messages are read to the arm their header names and written back to the bytes of their frame (held in part: the field order of CertificateVerify only). | `tls/test/messages_test.mdk`: "the messages are read, each to the arm its header names"; "every message is rewritten by messageBytes to the bytes of its frame" | M-M10: CertificateVerify's signature written before its scheme. red on the vendored CertificateVerify rows only. | held in part; seen red when added |
| C59 | The HelloRetryRequest names group 0x0017; each vendored ClientHello and ServerHello key share is found and compared with the RFC's public key block (held in part: E-M5 holds the group; E-M9 makes the extension not be found, and no control changes a compared byte). | `tls/test/messages_test.mdk`: "each ClientHello's key_share entry is the latest public key of the client before it"; "each ServerHello's key_share entry is the latest public key of the server before it"; "the HelloRetryRequest asks for group 0x0017" | E-M9 (above): the three tests red on this tree. E-M5: `the HelloRetryRequest: expected Ok 23 but got Err (Truncated 2 "key_exchange" 2 0)`. | held in part; re-run on this tree |
| C60 | Every ServerHello and the HelloRetryRequest select 0x0304 through `versionSelected`. | `tls/test/messages_test.mdk`: "every ServerHello and the HelloRetryRequest select TLS 1.3" | E-M4 on the vendored data: red on each (`expected Ok 772 but got Err (PartialElement 0 "versions" 3 2)`). | held; seen red when added |
| C61 | `messageOf` refuses a frame whose type byte is not its `msgType`'s code, or whose length is not the bytes after the header, as `UnusableField`. | `tls/test/messages_test.mdk`: "a frame whose header disagrees with its type or its length is refused" | M-M15: the type check removed. `a ClientHello header (01 00 00 20) on a frame of type Finished: expected Err (UnusableField 0 "msg_type" ...) but got Ok (FinishedMessage ...)`. M-M16: the length check removed: `a length of 5 over 32 bytes (14 00 00 05)` got Ok. | held; seen red when added |
| C62 | `frameBytes`, and so `messageBytes`, refuses a body over its type's bound, and a message of exactly the bound is written and read back through a `Joiner`. | `tls/test/messages_test.mdk`: "a message of exactly its type's maxMessage is written and read back through a joiner, one byte over is refused by the writer" | M-M17: the bound removed from `frameBytes` (`len > maxMessage t` becomes `len > maxMessage t + 99999999`). `EncryptedExtensions of 65537 body bytes` and `32742 suites written` got Ok. | held; seen red when added |
| C63 | A Certificate of 2^16 entries takes under 10 times as long to read as one of 2^14. | `tls/test/messages_test.mdk`: "scaling: a Certificate of 2^14 and one of 2^16 entries are read in linear time" | M-M13: the entries read by copying the rest of the list: 34.7x against 4.95x. | held; seen red when added |
| C64 | Both cipher suites are rows of the B.4 table, and the two `request_update` values are Appendix B tokens (held in part: C-M1 changes `tlsChacha20Poly1305Sha256` only; the other suite has no control). | `tls/test/codepoints_test.mdk`: "messages: each cipher suite is a row of the B.4 table"; "messages: each request_update value is a whole token of Appendix B" | C-M1: `tlsChacha20Poly1305Sha256 = 0x1304`: `TLS_CHACHA20_POLY1305_SHA256: expected True but got False`. C-M2: `update_requested` written as 02: `update_requested: expected True but got False`. | held in part; seen red when added |

### `tls/test/boundary_test.mdk`

| # | Claim | Test: file and title words | Control: label, named input, seen red | Status |
|---|---|---|---|---|
| C65 | `tls/lib` holds exactly the modules `expectedLib` names, the checker scans each and finds nothing. | `tls/test/boundary_test.mdk`: "real tree: tls/lib holds exactly the named modules, all scanned, no findings" | B-M1: an unlisted module added to `tls/lib`: `member 2 of 4: expected Ok ["lib/alert.mdk", ... "lib/wire.mdk"] but got Ok [..., "lib/extra.mdk", ...]`; a listed module (`alert`) moved away: the same assertion, `got Ok ["lib/codec_error.mdk", ...]`. | held; re-run on this tree |
| C66 | Under the `tls` boundary instance, `lib/` modules importing `xcrypto.lib.hkdf` and `x509.lib.algorithms` are clean; one spelling `xcrypto.vartime` and one that calls `println` are each found, and nothing else is found; a `lib/` module importing a dependency's test kit, or `x509`'s, is found. | `tls/test/boundary_test.mdk`: "scratch: lib modules importing xcrypto.lib.hkdf and x509.lib.algorithms are clean", "scratch: a lib module spelling xcrypto.vartime, and one that prints, are each found, and nothing else", "scratch: a lib module importing a dependency's test kit is found, and nothing else" and "scratch: a lib module importing x509's test kit is found" | B-M2: `pureDirs = []`. `member 4 of 4: expected Ok 7 but got Ok 0` (real tree). No result is recorded for the scratch tests. | the real-tree result was seen when the row was written; not re-run on this tree |


## Layout

| Path | Holds |
|---|---|
| `tls/medaka.toml` | the package `tls`, with dependencies on `../xcrypto` and `../x509` for the tests |
| `tls/lib/alert.mdk` | the alert level and description enumerations and their codes (RFC 8446 § 6, Appendix B.2) |
| `tls/lib/codec_error.mdk` | `CodecError`, the one error type of the codec, with `alertOf`, `errorOffset`, `shiftOffset` and its `Display` |
| `tls/lib/wire.mdk` | the presentation language of RFC 8446 § 3: windows over one input, numbers, fixed and variable-length vectors, the item loop, and the writers |
| `tls/lib/record.mdk` | record framing (§ 5.1, § 5.2) and the alert and change_cipher_spec payloads |
| `tls/lib/handshake.mdk` | the handshake header and the reassembly of messages from fragments (§ 4, § 5.1) |
| `tls/lib/extensions.mdk` | the extension block (§ 4.2) and the typed bodies of the extensions a client sends or reads, with their code points |
| `tls/lib/messages.mdk` | the handshake messages as one sum type, read from a frame and written as a framed message |
| `tls/testkit/rfc8448.mdk` | the loader of the labelled hex blocks and the records of the vendored RFC 8448, and the census of the vendored text |
| `tls/testkit/rfc8446.mdk` | Appendix B of the vendored RFC 8446 and the whole-token check of a code point |
| `tls/testkit/build.mdk` | the builder of presentation-language bytes for the tests, with lengths that may be untrue |
| `tls/testkit/codec.mdk` | what the tests share that imports `tls/lib`: the refusal helpers and the `Seen` result |
| `tls/testkit/{rfc8448,rfc8446,build,codec}_test.mdk` | each kit module against the value it must give |
| `tls/test/{alert,codec_error,wire,record,handshake,extensions,messages}_test.mdk` | each `lib/` module, over constructed inputs and the vendored data |
| `tls/test/codepoints_test.mdk` | rows for the code points `lib/` names, against Appendix B of the vendored RFC 8446 |
| `tls/test/vector_provenance_test.mdk` | the vendored files against their ledger rows |
| `tls/test/boundary_test.mdk` | the `tls` instance of the boundary checker of `xcrypto.testkit.boundary` |
| `tls/test/VECTORS.toml`, `tls/test/vectors/` | the ledger and the vendored `rfc8446.txt` and `rfc8448.txt` |

`tls/lib/` imports only the stdlib and `tls/lib/` itself. The tests and the
test kit import `xcrypto` and `x509` only for shared test helpers:
`xcrypto.testkit.{boundary,provenance,scratch,wycheproof}` and
`x509.testkit.shared` (`digest`, `expectLinear`, `mebibyte`). No `lib/` module
imports either project.

## Running the tests

Run one by hand from the repository root, with `MEDAKA_ROOT` set to it:

```sh
MEDAKA_ROOT="$PWD" ./medaka test tls/test/wire_test.mdk
```

The same form runs each test file in the table above, including
`tls/testkit/*_test.mdk`. A test that reads a vendored file, times a run or
spawns `medaka` is native only: `medaka test` binds no `readFile` under the
interpreter, and the interpreter has no tail calls, so a row that recurses
once per byte of 2^16 bytes stops it. Run under both engines, a whole file
that reads files is refused by the interpreter arm: its tests are reported as
errors and none runs (seen once, for `tls/test/record_test.mdk`: "`test "…"`
declarations reach the externs `readFile`, `getEnv`, which `medaka test` does
not provide under the interpreter, so no test was run"). The rows that need
neither are the ones whose title starts `domain:`, and `--filter "domain:"`
selects them:

```sh
MEDAKA_ROOT="$PWD" ./medaka test --engines eval,native --filter "domain:" tls/test/wire_test.mdk
```

That command runs, under both engines, the `domain:` rows of `alert_test.mdk`,
`codec_error_test.mdk`, `wire_test.mdk`, `record_test.mdk`,
`handshake_test.mdk`, `extensions_test.mdk`, `messages_test.mdk`,
`codepoints_test.mdk` and, in `tls/testkit/`, `build_test.mdk`,
`codec_test.mdk`, `rfc8446_test.mdk` and `rfc8448_test.mdk`. Every test of
`alert_test.mdk`, `codec_error_test.mdk` and `tls/testkit/codec_test.mdk` is a
`domain:` row, so those three also run whole under both engines. The other
prefixes are native only. A `large:` row builds an input at or near a size limit (2^14 to 2^18
bytes or elements) and compares it by `digest`, which recurses once per byte; a
`scaling:` row times two runs.

| Title prefix | Files | Selects |
|---|---|---|
| `domain:` | the twelve files above | the pure rows (both engines) |
| `large:` | `wire_test`, `record_test`, `handshake_test`, `extensions_test`, `messages_test` | the rows at the size limits |
| `scaling:` | the same five | the timing rows: the min of five runs at two sizes against a bound of 10 times |
| `vendored:` | `record_test`, `handshake_test`, `messages_test`, `testkit/rfc8446_test`, `testkit/rfc8448_test`, `testkit/build_test` | the rows over the vendored RFC text |
| `alert:`, `record:`, `handshake:`, `extensions:`, `messages:` | `codepoints_test` | the code points of one module against Appendix B |
| `real tree`, `control` | `vector_provenance_test` | the ledger over the real files, and its controls |
| `real tree`, `module list`, `scratch:` | `boundary_test` | the real-tree test and the two controls |

The wall times below were each measured once, one file after another, under
`nice`, on a 12-core box shared with other work, including `medaka test`'s own
compile of the file; no test holds them. Another box or another load moves
every figure, and a cold cache is slower.

| File | Wall time, whole file |
|---|---|
| `tls/test/boundary_test.mdk` | 63 s |
| `xcrypto/test/boundary_test.mdk` (for the sibling's checker, run once) | 61 s |
| `x509/test/boundary_test.mdk` | 31 s |
| `tls/test/messages_test.mdk` | 30 s |
| `tls/test/handshake_test.mdk` | 18 s |
| `tls/test/record_test.mdk` | 4 s |
| `tls/test/extensions_test.mdk` | 4 s |
| `tls/test/vector_provenance_test.mdk`, `codepoints_test.mdk`, `wire_test.mdk` | 3 s each |
| `tls/test/alert_test.mdk`, `codec_error_test.mdk` | 2 s each |
| `tls/testkit/{build,codec,rfc8446,rfc8448}_test.mdk` | 2 s or less each |

`--filter "domain:"` under both engines took between 1.5 and 5 s per file (the same
single measurement). The three boundary files' walls are one measured set, the
same in `xcrypto/README.md`, "Running the boundary tests" and `x509/README.md`;
`tls/test/boundary_test.mdk` also runs `x509`'s and `xcrypto`'s checks.

## The modules

### `tls/lib/alert.mdk`

`AlertLevel` is `Warning` (1), `Fatal` (2) or `OtherLevel n`, and
`AlertDescription` is the 27 names of RFC 8446 Appendix B.2 or
`OtherDescription n`. `levelOf` and `descriptionOf` are total over every `Int`:
a code that is not a name, the seven `_RESERVED` codes of B.2 included, reads
as `OtherLevel` or `OtherDescription`, because § 6 says an unknown alert must
be treated as an error alert and so must be readable. `descriptionCode` and
`levelCode` give the byte back. `fatal d` is the alert of level `Fatal` with
description `d`. `Display` of a description is the RFC's snake_case name, and
of an `OtherDescription n` its number. The module holds no reader of the alert
payload; `record` does.

### `tls/lib/codec_error.mdk`

`CodecError` has one constructor per class of refusal, and every constructor
carries first the byte offset and then the name of the field. A reader's offset
is into the input the outermost reader was given and names where the refused
field starts (a vector's length prefix, a number's first byte, or, for
`TrailingBytes`, the first byte left over). A writer's offset is into the
encoding it was asked to write, where the refused value would start.
`alertOf` names the alert of each class:

| Constructor | Alert | Class |
|---|---|---|
| `Truncated`, `LengthOutOfRange`, `PartialElement`, `TrailingBytes`, `EmptyRecord`, `MessageTooLarge` | `decode_error` | the syntax is broken, or a size bound is broken |
| `ForbiddenValue`, `Duplicate` | `illegal_parameter` | the syntax parses and a rule of the message alone forbids the value, or a type or group is repeated |
| `UnknownContentType`, `BadChangeCipherSpec`, `UnexpectedHandshakeType` | `unexpected_message` | a content type, a change_cipher_spec payload or a handshake type that is not allowed here (§ 5, § 5.1) |
| `RecordTooLong` | `record_overflow` | a record over its type's limit (§ 5.1, § 5.2) |
| `Unencodable`, `UnusableField` | `internal_error` | the codec's own caller gave a value a field cannot hold, bounds that cannot be used, or a `Frame` whose header disagrees with its type or length |

The mapping follows RFC 8446 § 6 and the places its text names. The test of
`alertOf` asserts the alert of every class; only `Duplicate` has a control seen
red (see "What is not claimed"). An unknown record content type is
`unexpected_message` (§ 5).

### `tls/lib/wire.mdk`

A `Reader` is one input and a window `[start, end)` of it. `readerOf` takes the
whole input without copying it; `uint8`, `uint16`, `uint24`, `uint32`, `fixed`,
`vector`, `opaqueVector` and `uint16Vector` return a value and the rest of the
window, and `vector` returns a vector's window, for the caller to read one
level at a time. The input is indexed, never sliced per field; `windowBytes`,
`fixed` and `opaqueVector` copy the one field they return. A field that runs
past the end of its window is `Truncated` even when the input goes on, so a
vector's contents never reach into the field after the vector.

A vector `<floor..ceiling>` has a length prefix as wide as the ceiling needs
(RFC 8446 § 3.4): 1 byte up to 255, 2 up to 65535, 3 up to 2^24 - 1, 4 up to
2^32 - 1; the floor plays no part. The length is checked against the bounds
(`LengthOutOfRange`), then the element size (`PartialElement`), then the bytes
left in the window (`Truncated`), before any byte of the contents is copied.
`Bounds` with a floor below zero or above the ceiling, a ceiling over 2^32 - 1,
and a negative size given to `fixed`, are `UnusableField` (the caller's fault),
so that no length can overflow an `Int`. `finish` refuses a window with anything
left in it (`TrailingBytes`).

`readItems` reads items one after another until the window is used up, with a
state passed from step to step; `readEach` is the same for a step with no
state. A step that consumes no byte is refused as `UnusableField` at the
window's start, naming `readItems`, so the loop always ends. `encodeAll` and
`encodeEach` are the writing counterparts.

The writers (`uint8Bytes` to `uint32Bytes`, `vectorBytes`, `uint16VectorBytes`)
never truncate or wrap: a value its field cannot hold, a length outside its
bounds, an element outside 0 to 65535 is `Unencodable`. Bounds a writer cannot
use (a floor below zero or above the ceiling, a ceiling over 2^32 - 1) give
`UnusableField`, not `Unencodable`. A vector's encoding is built as a list of
pieces joined once.

### `tls/lib/record.mdk`

`nextRecord` reads the next whole record from a window, or gives `None` when
none is whole yet. It judges the content type and the length as soon as the
five header bytes are there, before any of the fragment has arrived: an
unassigned type is `UnknownContentType`, a length over the type's limit is
`RecordTooLong` (2^14 bytes for handshake, alert and change_cipher_spec,
2^14 + 256 for application_data: § 5.1, § 5.2), and a zero-length handshake or
alert record is `EmptyRecord`. A zero-length application_data or
change_cipher_spec record is read; a ciphertext too short to hold its inner
content type is the protection layer's to refuse. `heartbeat(24)` has no
constructor and is refused as an unknown type. `legacy_record_version` is read
and kept and never judged (§ 5.1: it "MUST be ignored for all purposes");
`recordBytes` takes it as an argument and refuses one outside 0 to 65535.

`recordBytes` writes a record and refuses what `nextRecord` would refuse.
`fragments` cuts a payload into pieces of at most 2^14 bytes, and gives none
for none. `readAlert` takes exactly two bytes; an unknown level or description
is read, not refused. `alertBytes` refuses an `OtherDescription` or
`OtherLevel` that is not a byte, or that names an assigned code, so that no
value is written as another. `readChangeCipherSpec` takes exactly `01`
(`unexpected_message` otherwise, with the length and first byte of the payload).

### `tls/lib/handshake.mdk`

A message is a one-byte type, a `uint24` length and that many bytes. On the
wire the types are the ten of Appendix B.3 other than `message_hash(254)`,
which exists only as the synthetic message the key schedule hashes (§ 4.4.1):
`MessageHashType` is for `frameBytes`, and 254, every reserved and every
unassigned code read from bytes is `UnexpectedHandshakeType`.

A `Joiner` takes record fragments in order and gives `Frame`s (type, body and
encoding, the header and the body, which is what a transcript hashes). A push
adds a fragment to a queue and copies none of what is buffered; a pop copies
the one message it returns and leaves the rest as it was; the header may
straddle fragments. A message longer than `maxMessage` is refused as soon as
its four header bytes are whole, before any of its body is buffered. A bad
header that is not the first buffered message's is judged when it comes to the
front, at the pop that reaches it; an error's offset is into the stream of
fragments pushed. `isAligned` is true when no byte is buffered, which is what a
key change requires (§ 5.1). `frameBytes` writes the header and the body and
refuses a body over `maxMessage` of its type.

`maxMessage` is 2^16 bytes of body, and 2^18 for a Certificate. These bounds
are this codec's policy and are not in the RFC: a legal EncryptedExtensions,
NewSessionTicket or ClientHello can be longer, and the codec refuses it, in the
reader and in the writer alike. Two other libraries have constants of the same
size, in copies of their sources outside the tree: Go at go1.23.0 has
`maxHandshake = 65536` and `maxHandshakeCertificateMsg = 262144`
(`census/precedent/go_common.go`, lines 67 and 68), and rustls at 0.23.12 has
`MAX_HANDSHAKE_SIZE = 0xffff` (`census/precedent/rustls_deframer.rs`, line
721), both under `/var/tmp/medaka-sprints/tls-phase4-codec/`. Nothing here
claims how either library behaves beyond those constants. An observation of
OpenSSL 3.5.7's `s_server` on loopback is described in "What is not claimed".
A ClientHello of 32,745 cipher suites or more is legal and is refused here: its
smallest form (an empty session id, one compression method, the 7-byte floor of
the extension block) has a body of 48 + 2 * s bytes, which is over 2^16 from
s = 32,745.

### `tls/lib/extensions.mdk`

`extensionBlock` reads a vector of `Extension`s (`extension_type` and
`extension_data<0..2^16-1>`) under the `Bounds` its caller gives, because the
block's bounds vary with the message that holds it. Each extension's data is
read inside the block's window. A repeated type is `Duplicate` at the second
one, found with a `Set`, and the order is kept. `extensionBlockBytes` refuses
what the reader refuses.

The typed bodies, each reader taking an extension's data and refusing bytes
left after the structure, each writer giving the data:

- server_name (RFC 6066 § 3): a `ServerNameList<1..2^16-1>` of `host_name(0)`
  entries; another name type is `ForbiddenValue` and a second entry is
  `Duplicate`. The host name is kept as bytes; its form is not judged.
  `emptyBody` checks the empty data of EncryptedExtensions.
- supported_groups and signature_algorithms: lists of `uint16` under
  `<2..2^16-1>` and `<2..2^16-2>`; every code point is kept, assigned or not,
  reserved or not, the DSA code points the RFC 8448 ClientHellos offer included.
- supported_versions, in two forms: `versionsOffered` reads the ClientHello's
  `versions<2..254>` and `versionSelected` the ServerHello's exactly two bytes;
  each refuses the other's form.
- cookie: `cookie<1..2^16-1>`.
- key_share, in three forms: `keySharesOffered` reads the ClientHello's
  `client_shares<0..2^16-1>` with distinct groups (RFC 8446 § 4.2.8 lets a
  server refuse repeated groups; the codec refuses them in every reader of the
  form) and `key_exchange<1..2^16-1>`; `keyShareSelected` reads a ServerHello's
  one entry; `keyShareRetry` reads a HelloRetryRequest's group alone.

PSK, early data, padding and every other extension have no typed reader: they
are an `Extension` whose bytes the caller keeps. The extension types, groups
and signature schemes the module names are `Int` constants with their
Appendix B citation; `tls13` (0x0304) is held only by the vendored ServerHellos
because it is not an Appendix B token.

### `tls/lib/messages.mdk`

`HandshakeMessage` has an arm per message: `ClientHelloMessage`,
`ServerHelloMessage`, `HelloRetryRequestMessage`, `EncryptedExtensionsMessage`,
`CertificateRequestMessage`, `CertificateMessage`, `CertificateVerifyMessage`,
`FinishedMessage`, `NewSessionTicketMessage`, `EndOfEarlyDataMessage` and
`KeyUpdateMessage`. `messageOf hashLength frame` reads a `Frame`, and
`messageBytes` writes a message framed. A HelloRetryRequest is a ServerHello
whose `random` is SHA-256 of "HelloRetryRequest" (§ 4.1.3); it has its own arm,
chosen by that random, which `helloRetryRequestRandom` computes; the writers
keep the two arms disjoint.

What is judged is the syntax of a message and the rules a message alone
carries: every vector's bounds of Appendix B.3 as amended by erratum 8423 (a
ClientHello's extension block is `<7..2^16-1>`, not `<8..>`), the element
sizes, no byte after the last field, one extension of a type per block,
32-byte randoms, a session id of at most 32 bytes, a ServerHello's
`legacy_compression_method` of 0 (a ClientHello's compression methods are
kept as bytes), a KeyUpdate of 0 or 1 (`illegal_parameter` otherwise), a
`cert_data` and a ticket of at least one byte, and a Finished of exactly the
hash length the caller gives. Erratum 5682 (a CertificateRequest with no
extensions) is held, not applied: the floor stays 2. The offsets of an error
are into the frame's `encoding`, the header being bytes 0 to 3; `messageOf`
reads the `encoding` alone and never the `body`, and refuses a frame whose type
byte is not its `msgType`'s code or whose length is not the bytes after the
header (`UnusableField`).

`messageBytes` refuses what `messageOf` would refuse, with two exceptions: it
does not know the hash length, so a Finished of another length than the cipher
suite's is written and then refused by `messageOf`; and it refuses a message
whose body is over `maxMessage` of its type.

## The vendored RFCs

`tls/test/vectors/rfc8446.txt` and `tls/test/vectors/rfc8448.txt` are the RFC
Editor's texts, whole and unmodified, with the ledger `tls/test/VECTORS.toml`
(source `https://www.rfc-editor.org/rfc/`, licence "IETF Trust Legal Provisions
(BCP 78)", and a row per file with its SHA-256 and byte count). Each file's
copyright notice names BCP 78 and the IETF Trust's Legal Provisions
(`grep -n "BCP 78" tls/test/vectors/*.txt`). No test downloads them;
`vector_provenance_test.mdk` compares the vendored files with the ledger.

RFC 8448 is the oracle of the loader and of the tests of `record`, `handshake`
and `messages`. The census of its text (527 labelled hex blocks, 41 records
of which 14 are plaintext and 27 protected, 24 handshake payloads holding 40
messages of which 39 are whole message blocks) is typed once in
`testkit/rfc8448.mdk`, and the tests compare the loader's data with it. A
Python reader of the same text, outside the tree, also makes the census:
`/var/tmp/medaka-sprints/tls-phase4-codec/census/rfc8448_census.py`, with its
output in `rfc8448.out.txt` beside it.

Errata. RFC 8446 erratum 8423 (verified) is applied: a ClientHello's extension
block is `<7..2^16-1>`. Errata 5682 (a CertificateRequest's extension floor of
0) and 5874 (zero-length application data) are held for document update and
are not applied. RFC 8448's errata 5645 (X25519 private keys are clamped) and
5720 (its ClientHellos offer DSA code points that RFC 8446 forbids) are held;
the codec reads and keeps those code points. The errata lists the codec's
choices rest on are in `errata.py` and its outputs `errata8446.out.txt` and
`errata8448.out.txt`, outside the tree under
`/var/tmp/medaka-sprints/tls-phase4-codec/census/`; no test fetches them.

## The project boundary

`tls/lib/` may load the stdlib, `tls/lib/`, `xcrypto/lib/` and `x509/lib/`, and
may spell an import of the last two as `xcrypto.lib.<module>` and
`x509.lib.<module>`. It reaches `xcrypto/vartime/` only through `x509/lib/`: a
`tls/lib/` module that spells `xcrypto.vartime.<module>` is a finding, though
loading a `vartime` file that `x509/lib/` loads is not. It may not load a
dependency's `testkit/` or any `tls/testkit/` file. No `lib/` module imports
`xcrypto` or `x509` yet: the seven modules import only the stdlib and
`tls/lib/`. Keys, hashes and signatures are not in this project's codec at all.

`tls/test/boundary_test.mdk` runs `tlsBoundary`, the registered instance of the
boundary checker of `xcrypto/testkit/boundary.mdk`, through `checkBoundary`.
`lib` is a pure directory, fenced off from `testkit`, and its deps row names
`(xcrypto, lib)` and `(x509, lib)`. Because a deps row names them, the check
also runs `x509Boundary` and `xcryptoBoundary` over their trees, their findings
are reported as `tls`'s with the prefix `dependency x509: ` or
`dependency xcrypto: `, and `tls/medaka.toml` must declare both. No
`medaka.toml` may sit below `tls/`: the checker refuses one by its name in any
ASCII letter case or with U+212A for the `k`, and one whose directory the
filesystem resolves to `medaka.toml` under any other spelling. The rules, the
refusal classes C1 to C8 and what is not claimed are in `xcrypto/README.md`,
"What the checker is".

The real-tree test, "real tree: tls/lib holds exactly the named modules, all
scanned, no findings", holds that `tls/lib` holds exactly the modules its
`expectedLib` lists, that the checker scans that many and finds nothing. The
scratch tests build a project named `tls` inside `MEDAKA_ROOT`: "scratch: lib
modules importing xcrypto.lib.hkdf and x509.lib.algorithms are clean", "scratch:
a lib module spelling xcrypto.vartime, and one that prints, are each found, and
nothing else", "scratch: a lib module importing a dependency's test kit is
found, and nothing else" and "scratch: a lib module importing x509's test kit is
found". Because no real `lib/` module imports a dependency, only the scratch
tests and the matrix of `xcrypto/test/boundary_deps_test.mdk` exercise the deps
row.

## What is not claimed

- **Constant time, or any timing property.** No claim of constant time is made
  for anything in `tls/`. The scaling rows hold a ratio between two sizes of one input,
  which is a bound on growth on one box, not a bound on any time.
- **Security, validation, or audit by anyone else.** The codec judges syntax and
  the rules a message alone carries. No one outside the project has audited it.
- **Record protection, the key schedule, the transcript hash,
  `TLSInnerPlaintext`.** None exists here: no record is decrypted or
  authenticated, no key is derived, nothing is hashed except the one constant
  `helloRetryRequestRandom`. A record of type `application_data` is framed by
  its length and its ciphertext is not read.
- **The state machine, and every rule that compares a message with what was
  offered or with the state.** Version negotiation and the downgrade sentinels,
  the selected cipher suite and group, the echo of the session id, which
  extension may appear in which message, an extension nobody asked for, a
  second HelloRetryRequest, interleaving, warning-level alerts, change_cipher_spec
  timing, the rule that pre_shared_key is last, the length of a key share for its
  group, and the form of a host name (lower case, no trailing dot, no address
  literal) are not judged. `isAligned` is exposed for the engine's key-change
  rule, and only the tests use it.
- **PSK, 0-RTT and post-handshake authentication.** `pre_shared_key`,
  `early_data`, `psk_key_exchange_modes`, `post_handshake_auth`,
  `certificate_authorities`, `oid_filters`, ALPN, `record_size_limit`,
  `status_request` and the rest have no typed reader; they are read and written
  as an `Extension` of a type and bytes. A NewSessionTicket and an EndOfEarlyData
  message are read and written; what a ticket or an early-data indication means
  is not decoded.
- **Certificate contents.** `cert_data` is opaque bytes; `x509` reads it later.
  No `tls/lib` module imports `x509` or `xcrypto` yet; the boundary checker
  allows `xcrypto/lib` and `x509/lib` there, and keeps `xcrypto/vartime`
  reachable only through `x509/lib`.
- **Hostnames.** A server_name's host name is kept as bytes and not validated.
- **Held errata.** 5682 and 5874 of RFC 8446 are not applied, and the one
  verified erratum, 8423, is. RFC 8448's 5645 and 5720 do not change a
  structure here.
- **The codec's size bounds of 2^16 and 2^18.** They are policy, not the RFC's
  (see `lib/handshake.mdk` above). A legal message over them, a ClientHello of
  32,745 cipher suites or more included (see `lib/handshake.mdk` above), is
  refused by the reader and by the writer. The comparison with OpenSSL's bound
  is one observation (below), held by no test.
- **The OpenSSL comparison is a one-time observation, not a test.** The review
  that read this codec observed OpenSSL 3.5.7 once, on loopback; no test in the
  tree repeats it, and its files are outside the tree. In the review's scratch
  directory `/var/tmp/medaka-scratch/claude-0/-root-medaka--claude-worktrees-shimmying-herding-shamir/5abf6824-ac87-4fbb-acdc-1c6f71ec05cb/scratchpad/ossl/`:
  `run.sh` makes the captures (a plain handshake, a resumption with a ticket, a
  HelloRetryRequest, a server that asks for a client certificate, KeyUpdate),
  `s_ch131396.log` and `s_ch131397.log` are the `s_server` logs of a ClientHello
  header announcing 131396 body bytes (the largest the RFC's vector bounds
  allow: the server read on until the peer closed) and one announcing 131397
  (refused at once with `illegal_parameter`, "excessive message size"), and
  `../interop.sh` sends a ClientHello written by `messageBytes` to `s_server`.
  The planner made two more captures, `census/openssl/probe.sh` with
  `plain.msg` and `hrr.msg`, under `/var/tmp/medaka-sprints/tls-phase4-codec/`.
  What this codec read from them is recorded in that directory's
  `reports/REVIEW.md`, not here. Where this codec refuses an input, nothing
  here states what OpenSSL or any other implementation does with it, and no
  claim of agreement with one is made.
- **E-U1, an equivalent-looking mutant that is not.** The ceiling of
  signature_algorithms is 2^16 - 2. Raised to 2^16 - 1, the one length it
  newly lets past the bounds check is 65535, which is odd, and the element-size
  check refuses it with the same `decode_error`: no verdict and no alert
  changes. It is not equivalent in the error it returns: the
  `LengthOutOfRange` of a zero length names the ceiling (`0 2 65534` against
  `0 2 65535`), and on `ff ff` the class is `LengthOutOfRange` against
  `PartialElement`. The tests pin the payload and the class, so the change is
  caught by the ledger row on `signatureSchemes` and by nothing that checks
  only the verdict or the alert.
- **The parts of a row marked "held in part" that no control holds.** The test
  passes on each; only what the row's control covers is held:
  - C4: that `uint8`, `uint16` and `uint32` read big-endian (the control is
    `uint24`);
  - C11: that `uint16Bytes`, `uint24Bytes` and `uint32Bytes` refuse a value
    their field cannot hold (the control is `uint8Bytes 256`);
  - C12: that what is written reads back at each prefix width (the control
    fixes the width at 2);
  - C14: that a step consuming no byte is refused at the window's start, as
    `UnusableField` naming `readItems`, and that each step reads one item. The
    control shows only that without the check the test does not end;
  - C29: that a zero-length alert record is `EmptyRecord`, and that other types
    read empty (the control accepts a zero-length handshake);
  - C35: that a bad header after a popped message is judged when it comes to the
    front, and that an unassigned type is refused (the controls are
    `message_hash(254)`, the split header and reserved 3);
  - C48: that a signature_algorithms length above 2^16 - 2 is refused. E-U1
    changes only the ceiling the error names, so the refusal itself has no
    control; the claim made is the ceiling named;
  - C59: that each vendored key share's bytes are compared with the RFC's
    public key block. E-M9 makes the extension not be found; only the
    HelloRetryRequest's group (E-M5) is a control of a value;
  - C64: that the other cipher suite is a row of the B.4 table (the control
    changes `tlsChacha20Poly1305Sha256`);
  - C5, C21, C23 and C58: as their rows say.
- **Rows no change turns red, or no change was run on.** Each of these passes,
  and no change made to a copy of the code is named that turns it red, so none
  is held:
  - the text of each `CodecError` constructor, `errorOffset` of each, and
    `alertOf` of every class but `Duplicate` (`codec_error_test.mdk`); the
    `Display` of a description, `levelOf` and `levelCode`, the seven reserved
    codes and `fatal` (`alert_test.mdk`);
  - that the bounds `UnusableField` refuses (a floor below zero or above the
    ceiling, a ceiling over 2^32 - 1, a negative size to `fixed`) are refused;
  - W-M1 in its second form: a prefix width taken from the floor instead of the
    ceiling. On the control's named input, Bounds 0..32 on `20` + 32, floor and
    ceiling both need one byte, so the row reads the same; it is red on other
    rows (Bounds 0..256 reading 2, `00 01` + 1, `ff ff ff` + 1), which no
    control names;
  - that a 2^20-byte opaque vector reads in under 10 times the time of one a
    quarter its size (`wire_test.mdk`
    "scaling: a 2^20-byte opaque vector"): the row is one read, so no per-read
    copy can show there; and the same for W-M10 on that row;
  - that a vector whose three-byte prefix is 2^24 - 1 on a four-byte input is
    refused without allocating: the test pins the `Truncated` error and no
    allocation is measured;
  - the ledger's `[source]` text and the two controls that a file with no row
    and a row with no file are found (`vector_provenance_test.mdk`), which
    are the controls of `xcrypto`'s `checkLedger`;
  - the loader's counts of records by content type and by version, its
    constructed rows (hex of another form, prose ending a block, a field line
    that is not hex), and the rebuild of the 41 records by `testkit/build.mdk`;
  - V-M5 in the form "a token whose name appears in Appendix B with another
    value only outside it": no such token exists (124 tokens
    in Appendix B, 109 outside it, and every outside token whose name is in
    Appendix B has a value Appendix B has too, searched once). It is held for
    `blue(5)` and `apple(0)`, which the body has and Appendix B does not;
  - `alertBytes`' refusals of an `OtherDescription` or `OtherLevel` that is not
    a byte or names an assigned code; `recordBytes`' refusal of a version
    outside 0 to 65535; `frameBytes`' refusal of a body over 2^24 - 1 (a
    body over `maxMessage` is held, M-M17);
  - the rows of `codepoints_test.mdk` for groups, signature schemes, content
    types, handshake types and the two levels, and its rows that a code other
    than its own is not in Appendix B; `tls13` (0x0304), which is not an
    Appendix B token and is held by the vendored ServerHellos;
  - that a ClientHello's `legacy_compression_methods` are kept raw; a
    ServerHello's extension floor of 6, EncryptedExtensions' floor of 0,
    NewSessionTicket's extension ceiling of 2^16 - 2, the nonce and
    `certificate_list` ceilings; the order of a ClientHello's extensions;
  - the writer refusals of `messages`, `extensions` and `wire` other than the
    ones a row above names, and `extensionNamed` and the extension order of a
    block; `emptyBody`;
  - the field order of every message arm but CertificateVerify's (the
    vendored messages are written back byte for byte, and no change to one
    arm's order is named);
  - that `testkit/` imports no `tls/lib` module and `lib/` imports no
    `testkit`: read from the import lists, and the boundary test's fence names
    only `lib` against `testkit`.
- **Interpreter and native agree for every test.** The `domain:` rows run under
  both engines and pass. The `vendored:`, `large:`, `scaling:` rows and the
  boundary and provenance tests run natively only, so nothing here states how
  the interpreter reads a 2^16-byte input.
- **The stdlib's `Debug` of `Bytes`.** It is quadratic (a 1 MiB value compared
  with `expectEqual` did not finish in 200 s once, in the x509 work, and no
  test here holds it), so the tests of large values compare a length and the
  hash `digest` gives, which is weaker than comparing the bytes.
- **Wall times, ratios and seconds.** Every figure of that kind in this README
  was measured once; no test holds one except the bound of 10 times of the
  scaling rows.
