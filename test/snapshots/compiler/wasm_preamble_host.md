# META
source_lines=736
stages=DESUGAR,MARK
# SOURCE
-- The module's side of the host functions for files, the environment, arguments and
-- standard input.

import support.diag_codes.{DiagCode(..)}
import backend.wasm_preamble_text.{WatCall, asciiU8arrWat}

-- The host's side of files, the environment, arguments and standard input.  A `$str`
-- cannot cross to the host, so a string crosses a byte at a time.
--
--   To the host: `mdk_path_reset`, then `mdk_path_push` for each byte of a path or name.
--   From the host: it keeps the bytes of a result, and the module reads `mdk_result_len`
--     and then `mdk_result_word(i)` for each into a new `$str` (`$mdk_io_result_to_str`),
--     as UTF-8 (`$mdk_u8_to_str_lossy`).
--   The host function between the two takes no string and answers an i32: 1 for `Ok` or
--     `Some`, 0 for `Err` or `None`, with the value or the message as the result.
--   A file extern whose path is an authority sends its grant first (`$mdk_push_grant`):
--     `mdk_grant_reset`, then `mdk_grant_push` for each byte of an element and -1 after
--     it.  No element is the whole domain.  The host confines the path to that grant and
--     to every enclosing declared bound of the same mode, as medaka_rt.c's mdk_judge
--     does, and a refusal is an `Err` of the extern's result.
--   An extern whose result is no `Result` answers 2 for a refusal, whose message is the
--     result; `$mdk_refused_panic` stops the program with it.
--
-- `readFile`'s `Err` for contents that are not UTF-8 starts with the EILSEQ token, as
-- medaka_rt.c's mdk_read_file words it.
notUtf8PrefixWat : String
notUtf8PrefixWat = asciiU8arrWat "EILSEQ: "

notUtf8SuffixWat : String
notUtf8SuffixWat =
  asciiU8arrWat ": not valid UTF-8 (use readFileBytes for raw bytes)"

export
ioPushPathLines : WatCall -> List String
ioPushPathLines callW = [
  "  ;; push a $str's bytes to the host path buffer (reset first).",
  "  (func $mdk_push_path (param $s (ref $str))",
  "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)",
  "    (\{callW "mdk_path_reset" 0})",
  "    (local.set $b (struct.get $str $bytes (local.get $s)))",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (\{callW "mdk_path_push" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    )",
]

-- Only rename pushes a second path; the helper is emitted for it alone.
export
ioPushPathMoreLines : WatCall -> List String
ioPushPathMoreLines callW = [
  "  ;; append a $str's bytes to the host path buffer (rename's second path).",
  "  (func $mdk_push_path_more (param $s (ref $str))",
  "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)",
  "    (local.set $b (struct.get $str $bytes (local.get $s)))",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (\{callW "mdk_path_push" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    )",
]

-- A grant is the W7 cons list of $str elements; Nil is an i31.
export
ioPushGrantLines : WatCall -> List String
ioPushGrantLines callW = [
  "  ;; push a grant (List String) to the host grant buffer (reset first).",
  "  (func $mdk_push_grant (param $g (ref eq))",
  "    (local $cell (ref $C_Cons)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)",
  "    (\{callW "mdk_grant_reset" 0})",
  "    (block $done (loop $next",
  "      (br_if $done (i32.eqz (ref.test (ref $C_Cons) (local.get $g))))",
  "      (local.set $cell (ref.cast (ref $C_Cons) (local.get $g)))",
  "      (local.set $b (struct.get $str $bytes (ref.cast (ref $str) (struct.get $C_Cons 1 (local.get $cell)))))",
  "      (local.set $n (array.len (local.get $b)))",
  "      (local.set $i (i32.const 0))",
  "      (block $d (loop $l",
  "        (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "        (\{callW "mdk_grant_push" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "        (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "      (\{callW "mdk_grant_push" 1} (i32.const -1))",
  "      (local.set $g (struct.get $C_Cons 2 (local.get $cell))) (br $next)))",
  "    )",
]

-- Only rename pushes a second grant; the helper is emitted for it alone.
export
ioPushGrantMoreLines : WatCall -> List String
ioPushGrantMoreLines callW = [
  "  ;; append a grant to the host grant buffer (rename's second grant).",
  "  (func $mdk_push_grant_more (param $g (ref eq))",
  "    (local $cell (ref $C_Cons)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)",
  "    (block $done (loop $next",
  "      (br_if $done (i32.eqz (ref.test (ref $C_Cons) (local.get $g))))",
  "      (local.set $cell (ref.cast (ref $C_Cons) (local.get $g)))",
  "      (local.set $b (struct.get $str $bytes (ref.cast (ref $str) (struct.get $C_Cons 1 (local.get $cell)))))",
  "      (local.set $n (array.len (local.get $b)))",
  "      (local.set $i (i32.const 0))",
  "      (block $d (loop $l",
  "        (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "        (\{callW "mdk_grant_push" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "        (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "      (\{callW "mdk_grant_push" 1} (i32.const -1))",
  "      (local.set $g (struct.get $C_Cons 2 (local.get $cell))) (br $next)))",
  "    )",
]

-- A refusal from an extern that returns no Result panics, as medaka_rt.c
-- mdk_panic prints it: the E-PANIC banner, the message, a newline.
export
ioRefusedPanicLines : WatCall -> List String
ioRefusedPanicLines callW = [
  "  ;; the host's refusal message (result channel) as an E-PANIC line, then trap.",
  "  (func $mdk_refused_panic",
  "    (\{callW "mdk_err_u8arr" 1} \{panicBannerWat})",
  "    (\{callW "mdk_err_u8arr" 1} (\{callW "mdk_io_result_bytes" 1} (i32.const 0)))",
  "    (\{callW "mdk_write_err_byte" 1} (i32.const 10))",
  "    (unreachable))",
  "  (func $mdk_err_u8arr (param $b (ref $u8arr))",
  "    (local $i i32) (local $n i32)",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (\{callW "mdk_write_err_byte" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    )",
]

panicBannerWat : String
panicBannerWat = asciiU8arrWat "runtime error [\{EPanic}]: "

export
ioResultLines : WatCall -> List String
ioResultLines callW = [
  "  ;; copy the host result buffer from $off on into a fresh $u8arr, four bytes a",
  "  ;; host call.",
  "  (func $mdk_io_result_bytes (param $off i32) (result (ref $u8arr))",
  "    (local $n i32) (local $i i32) (local $w i32) (local $buf (ref $u8arr))",
  "    (local.set $n (i32.sub (\{callW "mdk_result_len" 0}) (local.get $off)))",
  "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (if (i32.and (local.get $i) (i32.const 3))",
  "        (then (local.set $w (i32.shr_u (local.get $w) (i32.const 8))))",
  "        (else (local.set $w (\{callW "mdk_result_word" 1} (i32.add (local.get $off) (local.get $i))))))",
  "      (array.set $u8arr (local.get $buf) (local.get $i) (local.get $w))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (local.get $buf))",
  "  ;; the host result buffer as a $str, read as UTF-8 by $mdk_u8_to_str_lossy.",
  "  (func $mdk_io_result_to_str (result (ref $str))",
  "    (\{callW "mdk_u8_to_str_lossy" 1} (\{callW "mdk_io_result_bytes" 1} (i32.const 0))))",
]

export
ioReadFileLines : WatCall -> List String
ioReadFileLines callW = [
  "  ;; readFile's Err for contents that are not UTF-8: a fixed ASCII token prefix, the",
  "  ;; path, then a fixed ASCII suffix, byte-identical to medaka_rt.c mdk_read_file.",
  "  (func $mdk_str_not_utf8 (param $path (ref $str)) (result (ref $str))",
  "    (local $pb (ref $u8arr)) (local $pl i32) (local $pfx (ref $u8arr)) (local $sfx (ref $u8arr)) (local $out (ref $u8arr))",
  "    (local.set $pb (struct.get $str $bytes (local.get $path)))",
  "    (local.set $pl (array.len (local.get $pb)))",
  "    (local.set $pfx \{notUtf8PrefixWat})",
  "    (local.set $sfx \{notUtf8SuffixWat})",
  "    (local.set $out (array.new $u8arr (i32.const 0) (i32.add (i32.add (array.len (local.get $pfx)) (local.get $pl)) (array.len (local.get $sfx)))))",
  "    (array.copy $u8arr $u8arr (local.get $out) (i32.const 0) (local.get $pfx) (i32.const 0) (array.len (local.get $pfx)))",
  "    (array.copy $u8arr $u8arr (local.get $out) (array.len (local.get $pfx)) (local.get $pb) (i32.const 0) (local.get $pl))",
  "    (array.copy $u8arr $u8arr (local.get $out) (i32.add (array.len (local.get $pfx)) (local.get $pl)) (local.get $sfx) (i32.const 0) (array.len (local.get $sfx)))",
  "    (struct.new $str (i32.add (i32.add (array.len (local.get $pfx)) (struct.get $str $cp_count (local.get $path))) (array.len (local.get $sfx))) (local.get $out)))",
  "  ;; readFile : $str path -> Result String String.  1=Ok contents / 0=Err message.",
  "  ;; Contents that are not UTF-8 are an Err naming the path (medaka_rt.c mdk_read_file).",
  "  (func $mdk_read_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (local $st i32) (local $buf (ref $u8arr)) (local $c i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (local.set $st (\{callW "mdk_read_file" 0}))",
  "    (if (i32.eqz (local.get $st))",
  "      (then (return (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
  "    (local.set $buf (\{callW "mdk_io_result_bytes" 1} (i32.const 0)))",
  "    (local.set $c (\{callW "mdk_utf8_valid_count" 1} (local.get $buf)))",
  "    (if (result (ref eq)) (i32.ge_s (local.get $c) (i32.const 0))",
  "      (then (struct.new $C_Ok (i32.const 0) (struct.new $str (local.get $c) (local.get $buf))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_str_not_utf8" 1} (local.get $path))))))",
]

-- A read job is a `$refbox` holding the read's `Result` struct until it is taken,
-- then the i31 0, or the i31 1 after a cancel; no `Result` is an i31.  The two
-- `Err` texts are the tree evaluator's (`pReadJobTake`).
export
readJobRuntimeLines : List String
readJobRuntimeLines = [
  "  (func $mdk_read_job_take (param $job (ref eq)) (result (ref eq))",
  "    (local $cell (ref $refbox)) (local $held (ref eq))",
  "    (local.set $cell (ref.cast (ref $refbox) (local.get $job)))",
  "    (local.set $held (struct.get $refbox 0 (local.get $cell)))",
  "    (struct.new $C_Some (i32.const 0)",
  "      (if (result (ref eq)) (ref.test (ref i31) (local.get $held))",
  "        (then (struct.new $C_Err (i32.const 1)",
  "          (if (result (ref $str)) (i32.eqz (i31.get_u (ref.cast (ref i31) (local.get $held))))",
  "            (then \{asciiStrWat "EINVAL: the result of the read was taken before"})",
  "            (else \{asciiStrWat "ECANCELED: the read was cancelled"}))))",
  "        (else",
  "          (struct.set $refbox 0 (local.get $cell) (ref.i31 (i32.const 0)))",
  "          (local.get $held)))))",
  "  (func $mdk_read_job_cancel (param $job (ref eq)) (result (ref eq))",
  "    (struct.set $refbox 0 (ref.cast (ref $refbox) (local.get $job)) (ref.i31 (i32.const 1)))",
  "    (ref.i31 (i32.const 1)))",
]

-- A `$str` of ASCII text, whose byte count is its character count.
asciiStrWat : String -> String
asciiStrWat s =
  "(struct.new $str (i32.const \{intToString (stringLength s)}) \{asciiU8arrWat s})"

export
ioFetchTextLines : WatCall -> List String
ioFetchTextLines callW = [
  "  ;; fetchText : $str url -> grant -> Result String String.  1=Ok body / 0=Err message.",
  "  ;; The host import answers with a promise, so under JSPI the guest suspends in the call.",
  "  (func $mdk_fetch_text_io (param $url (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $url))",
  "    (if (result (ref eq)) (\{callW "mdk_fetch_text" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioPathPresenceLines : String -> WatCall -> List String
ioPathPresenceLines symbol callW = [
  "  ;; \{symbol} : $str path -> Bool (i31 ordinal: False=0 / True=1); 2 = refused.",
  "  (func $\{symbol}_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (local $r i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (local.set $r (\{callW symbol 0}))",
  "    (if (i32.eq (local.get $r) (i32.const 2)) (then (\{callW "mdk_refused_panic" 0})))",
  "    (ref.i31 (local.get $r)))",
]

export
ioCanonicalizeLines : WatCall -> List String
ioCanonicalizeLines callW = [
  "  ;; canonicalizePath : $str path -> Result String String.  1=Ok path / 0=Err message.",
  "  (func $mdk_canonicalize_path_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_canonicalize_path" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioWriteFileLines : WatCall -> List String
ioWriteFileLines callW = [
  "  ;; writeFile : $str path -> $str contents -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  ;; The contents' bytes stream to the host's write buffer, as writeFileBytes streams its array.",
  "  (func $mdk_write_file_io (param $path (ref $str)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (\{callW "mdk_write_file_reset" 0})",
  "    (local.set $b (struct.get $str $bytes (local.get $s)))",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (\{callW "mdk_write_file_push" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (if (result (ref eq)) (\{callW "mdk_write_file" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioWriteFileModeLines : WatCall -> List String
ioWriteFileModeLines callW = [
  "  ;; writeFileMode : $str path -> Int mode -> $str contents -> Result String Unit.",
  "  ;; 1=Ok () / 0=Err msg.  The contents stream to the host's write buffer; the host sets",
  "  ;; the file's mode before the first byte is written.",
  "  (func $mdk_write_file_mode_io (param $path (ref $str)) (param $mode (ref eq)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (\{callW "mdk_write_file_reset" 0})",
  "    (local.set $b (struct.get $str $bytes (local.get $s)))",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (\{callW "mdk_write_file_push" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (if (result (ref eq)) (\{callW "mdk_write_file_mode" 1} (i32.wrap_i64 (\{callW "mdk_unbox_int" 1} (local.get $mode))))",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioAppendFileLines : WatCall -> List String
ioAppendFileLines callW = [
  "  ;; appendFile : $str path -> $str contents -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  ;; The contents' bytes stream to the host's write buffer; the host appends them.",
  "  (func $mdk_append_file_io (param $path (ref $str)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (\{callW "mdk_write_file_reset" 0})",
  "    (local.set $b (struct.get $str $bytes (local.get $s)))",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (\{callW "mdk_write_file_push" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (if (result (ref eq)) (\{callW "mdk_append_file" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioRenameLines : WatCall -> List String
ioRenameLines callW = [
  "  ;; rename : $str src -> $str dst -> src grant -> dst grant -> Result String Unit.",
  "  ;; The grants share the grant channel (-2 ends the first), the paths the path channel;",
  "  ;; the host splits the path buffer at the source's byte length.",
  "  (func $mdk_rename_io (param $src (ref $str)) (param $dst (ref $str)) (param $gs (ref eq)) (param $gd (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $gs))",
  "    (\{callW "mdk_grant_push" 1} (i32.const -2))",
  "    (\{callW "mdk_push_grant_more" 1} (local.get $gd))",
  "    (\{callW "mdk_push_path" 1} (local.get $src))",
  "    (\{callW "mdk_push_path_more" 1} (local.get $dst))",
  "    (if (result (ref eq)) (\{callW "mdk_rename" 1} (array.len (struct.get $str $bytes (local.get $src))))",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioListDirLines : WatCall -> List String
ioListDirLines callW = [
  "  ;; listDir : $str path -> Result String (List String).  The host answers each entry's",
  "  ;; name followed by a NUL byte; the list is built from the last entry back.",
  "  (func $mdk_list_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (local $buf (ref $u8arr)) (local $name (ref $u8arr)) (local $acc (ref eq))",
  "    (local $pos i32) (local $end i32) (local $k i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (i32.eqz (\{callW "mdk_list_dir" 0}))",
  "      (then (return (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
  "    (local.set $buf (\{callW "mdk_io_result_bytes" 1} (i32.const 0)))",
  "    (local.set $acc (ref.i31 (i32.const 1)))",
  "    (local.set $pos (array.len (local.get $buf)))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.le_s (local.get $pos) (i32.const 0)))",
  "      (local.set $end (i32.sub (local.get $pos) (i32.const 1)))",
  "      (local.set $k (local.get $end))",
  "      (block $s (loop $m",
  "        (br_if $s (i32.eqz (local.get $k)))",
  "        (br_if $s (i32.eqz (array.get_u $u8arr (local.get $buf) (i32.sub (local.get $k) (i32.const 1)))))",
  "        (local.set $k (i32.sub (local.get $k) (i32.const 1))) (br $m)))",
  "      (local.set $name (array.new $u8arr (i32.const 0) (i32.sub (local.get $end) (local.get $k))))",
  "      (array.copy $u8arr $u8arr (local.get $name) (i32.const 0) (local.get $buf) (local.get $k) (i32.sub (local.get $end) (local.get $k)))",
  "      (local.set $acc (struct.new $C_Cons (i32.const 0) (\{callW "mdk_u8_to_str_lossy" 1} (local.get $name)) (local.get $acc)))",
  "      (local.set $pos (local.get $k)) (br $l)))",
  "    (struct.new $C_Ok (i32.const 0) (local.get $acc)))",
]

export
ioStatFileLines : WatCall -> List String
ioStatFileLines callW = [
  "  ;; statFile : $str path -> Result String (Int, Bool, Bool, Float): size, isDir, isFile,",
  "  ;; mtime in seconds.  The host answers each field of the stat it took as an f64.",
  "  (func $mdk_stat_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_stat_file" 0})",
  "      (then (struct.new $C_Ok (i32.const 0)",
  "        (struct.new $C_Tup4 (i32.const 0)",
  "          (\{callW "mdk_box_int" 1} (i64.trunc_f64_s (\{callW "mdk_stat_field" 1} (i32.const 0))))",
  "          (ref.i31 (i32.trunc_f64_s (\{callW "mdk_stat_field" 1} (i32.const 1))))",
  "          (ref.i31 (i32.trunc_f64_s (\{callW "mdk_stat_field" 1} (i32.const 2))))",
  "          (struct.new $float (\{callW "mdk_stat_field" 1} (i32.const 3))))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioCreatePrivateEntryLines : WatCall -> List String
ioCreatePrivateEntryLines callW = [
  "  (func $mdk_create_private_entry_io (param $path (ref $str)) (param $directory (ref eq)) (param $g (ref eq)) (result (ref eq))",
  "    (local $status i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (local.set $status (\{callW "mdk_create_private_entry" 1} (i31.get_u (ref.cast (ref i31) (local.get $directory)))))",
  "    (if (result (ref eq)) (i32.eqz (local.get $status))",
  "      (then (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.eq (local.get $status) (i32.const 1)))))))",
]

export
ioMakeDirLines : WatCall -> List String
ioMakeDirLines callW = [
  "  ;; makeDir : $str path -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  (func $mdk_make_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_make_dir" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioRemoveFileLines : WatCall -> List String
ioRemoveFileLines callW = [
  "  ;; removeFile : $str path -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  (func $mdk_remove_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_remove_file" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioRemoveDirLines : WatCall -> List String
ioRemoveDirLines callW = [
  "  ;; removeDir : $str path -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  (func $mdk_remove_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_remove_dir" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioFsyncLines : WatCall -> List String
ioFsyncLines callW = [
  "  ;; fsync : $str path -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  (func $mdk_fsync_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_fsync" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioFileModeLines : WatCall -> List String
ioFileModeLines callW = [
  "  ;; fileMode : $str path -> Result String Int: the permission bits, 0 to 4095.  The host",
  "  ;; takes the stat that statFile takes and answers its mode field, field 4.",
  "  (func $mdk_file_mode_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_file_mode" 0})",
  "      (then (struct.new $C_Ok (i32.const 0)",
  "        (\{callW "mdk_box_int" 1} (i64.trunc_f64_s (\{callW "mdk_stat_field" 1} (i32.const 4))))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioIsSymlinkLines : WatCall -> List String
ioIsSymlinkLines callW = [
  "  ;; isSymlink : $str path -> Result String Bool.  The host answers 2=Ok True / 1=Ok False",
  "  ;; / 0=Err msg, judging the entry itself and never following a link.",
  "  (func $mdk_is_symlink_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (local $status i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (local.set $status (\{callW "mdk_is_symlink" 0}))",
  "    (if (result (ref eq)) (i32.eqz (local.get $status))",
  "      (then (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.eq (local.get $status) (i32.const 2)))))))",
]

export
ioSetFileModeLines : WatCall -> List String
ioSetFileModeLines callW = [
  "  ;; setFileMode : $str path -> Int mode -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  (func $mdk_set_file_mode_io (param $path (ref $str)) (param $mode (ref eq)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_set_file_mode" 1} (i32.wrap_i64 (\{callW "mdk_unbox_int" 1} (local.get $mode))))",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioMakeTempDirLines : WatCall -> List String
ioMakeTempDirLines callW = [
  "  ;; makeTempDir : $str prefix -> Result String String.  1=Ok the new directory's path on",
  "  ;; the result channel / 0=Err msg.",
  "  (func $mdk_make_temp_dir_io (param $prefix (ref $str)) (result (ref eq))",
  "    (\{callW "mdk_push_path" 1} (local.get $prefix))",
  "    (if (result (ref eq)) (\{callW "mdk_make_temp_dir" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioReadLinkLines : WatCall -> List String
ioReadLinkLines callW = [
  "  ;; readLink : $str path -> Result String String.  1=Ok the link's text / 0=Err message.",
  "  (func $mdk_read_link_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_read_link" 0})",
  "      (then (struct.new $C_Ok (i32.const 0) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioCreateSymlinkLines : WatCall -> List String
ioCreateSymlinkLines callW = [
  "  ;; createSymlink : $str target -> $str path -> path grant -> Result String Unit.  Both",
  "  ;; strings go on the path channel, the target first; the host splits the buffer at the",
  "  ;; target's byte length.  1=Ok () / 0=Err msg.",
  "  (func $mdk_create_symlink_io (param $target (ref $str)) (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $target))",
  "    (\{callW "mdk_push_path_more" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_create_symlink" 1} (array.len (struct.get $str $bytes (local.get $target))))",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioSetModifiedTimeLines : WatCall -> List String
ioSetModifiedTimeLines callW = [
  "  ;; setModifiedTime : $str path -> f64 seconds -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  (func $mdk_set_modified_time_io (param $path (ref $str)) (param $t f64) (param $g (ref eq)) (result (ref eq))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (if (result (ref eq)) (\{callW "mdk_set_modified_time" 1} (local.get $t))",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

export
ioGetEnvLines : WatCall -> List String
ioGetEnvLines callW = [
  "  ;; getEnv : $str name -> Option String.  1=Some value / 0=None.",
  "  (func $mdk_get_env_io (param $name (ref $str)) (result (ref eq))",
  "    (local $st i32)",
  "    (\{callW "mdk_push_path" 1} (local.get $name))",
  "    (local.set $st (\{callW "mdk_get_env" 0}))",
  "    (if (result (ref eq)) (local.get $st)",
  "      (then (struct.new $C_Some (i32.const 0) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (ref.i31 (i32.const 1)))))",
]

export
ioReadLineLines : WatCall -> List String
ioReadLineLines callW = [
  "  ;; readLine : Unit -> String.  The host answers 1 with a line (its newline",
  "  ;; stripped) on the result channel, or 0 at end of input, where the channel is empty.",
  "  (func $mdk_read_line_io (result (ref eq))",
  "    (drop (\{callW "mdk_read_line" 0}))",
  "    (\{callW "mdk_io_result_to_str" 0}))",
  "  ;; readLineOpt : Unit -> Option String.  0 is None.",
  "  (func $mdk_read_line_opt_io (result (ref eq))",
  "    (if (result (ref eq)) (\{callW "mdk_read_line" 0})",
  "      (then (struct.new $C_Some (i32.const 0) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (ref.i31 (i32.const 1)))))",
]

export
ioReadAllLines : WatCall -> List String
ioReadAllLines callW = [
  "  ;; readAll : Unit -> String.  The rest of the host's stdin buffer.",
  "  (func $mdk_read_all_io (result (ref eq))",
  "    (\{callW "mdk_read_all" 0})",
  "    (\{callW "mdk_io_result_to_str" 0}))",
]

-- readAllBytes : Unit -> Array Int.  The host's stdin buffer, left on the result
-- channel as bytes, one array element per byte.
export
ioReadAllBytesLines : WatCall -> List String
ioReadAllBytesLines callW = [
  "  ;; readAllBytes : Unit -> Array Int.  The rest of the host's stdin buffer, undecoded.",
  "  (func $mdk_read_all_bytes_io (result (ref eq))",
  "    (local $len i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))",
  "    (\{callW "mdk_read_all" 0})",
  "    (local.set $b (\{callW "mdk_io_result_bytes" 1} (i32.const 0)))",
  "    (local.set $len (array.len (local.get $b)))",
  "    (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $len)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $len)))",
  "      (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (local.get $out))",
]

export
ioReadExactlyLines : WatCall -> List String
ioReadExactlyLines callW = [
  "  ;; readExactly : Int -> Option String.  1=Some the n bytes / 0=None (end of input",
  "  ;; or a short read, whose bytes the host has consumed).",
  "  (func $mdk_read_exactly_io (param $n i64) (result (ref eq))",
  "    (if (result (ref eq)) (\{callW "mdk_read_exactly" 1} (local.get $n))",
  "      (then (struct.new $C_Some (i32.const 0) (\{callW "mdk_io_result_to_str" 0})))",
  "      (else (ref.i31 (i32.const 1)))))",
]

-- executablePath : Unit -> String.  The host's path (always 1) on the result channel.
export
ioExecutablePathLines : WatCall -> List String
ioExecutablePathLines callW = [
  "  (func $mdk_executable_path_io (result (ref eq))",
  "    (drop (\{callW "mdk_executable_path" 0}))",
  "    (\{callW "mdk_io_result_to_str" 0}))",
]

export
ioArgsLines : WatCall -> List String
ioArgsLines callW = [
  "  ;; build a $str from the i-th host arg (mdk_arg_len(i) + mdk_arg_byte(i,j)).",
  "  (func $mdk_arg_to_str (param $idx i32) (result (ref $str))",
  "    (local $n i32) (local $j i32) (local $buf (ref $u8arr))",
  "    (local.set $n (\{callW "mdk_arg_len" 1} (local.get $idx)))",
  "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))",
  "    (local.set $j (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $j) (local.get $n)))",
  "      (array.set $u8arr (local.get $buf) (local.get $j) (\{callW "mdk_arg_byte" 2} (local.get $idx) (local.get $j)))",
  "      (local.set $j (i32.add (local.get $j) (i32.const 1))) (br $l)))",
  "    (\{callW "mdk_u8_to_str_lossy" 1} (local.get $buf)))",
  "  ;; args : Unit -> List String.  Fold a Cons chain right-to-left ending in Nil.",
  "  (func $mdk_args_io (result (ref eq))",
  "    (local $c i32) (local $i i32) (local $acc (ref eq))",
  "    (local.set $c (\{callW "mdk_args_count" 0}))",
  "    (local.set $acc (ref.i31 (i32.const 1)))",  -- Nil
  "    (local.set $i (i32.sub (local.get $c) (i32.const 1)))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.lt_s (local.get $i) (i32.const 0)))",
  "      (local.set $acc (struct.new $C_Cons (i32.const 0) (\{callW "mdk_arg_to_str" 1} (local.get $i)) (local.get $acc)))",
  "      (local.set $i (i32.sub (local.get $i) (i32.const 1))) (br $l)))",
  "    (local.get $acc))",
]

export
copyFileLines : WatCall -> List String
copyFileLines callW = [
  "  ;; copyFile : src path -> dst path -> src grant -> dst grant -> Result String Unit.",
  "  ;; A NUL in the destination is refused with the host's EINVAL text before the source is",
  "  ;; granted or read, the order every other engine takes; a NUL in the source is refused",
  "  ;; by the host at the read.",
  "  (func $mdk_copy_file_io (param $src (ref $str)) (param $dst (ref $str)) (param $gs (ref eq)) (param $gd (ref eq)) (result (ref eq))",
  "    (local $r (ref eq)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)",
  "    (local.set $b (struct.get $str $bytes (local.get $dst)))",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (if (i32.eqz (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "        (then (return (struct.new $C_Err (i32.const 1) (\{callW "mdk_u8_to_str_lossy" 1}",
  "          (array.new_fixed $u8arr 20 (i32.const 69) (i32.const 73) (i32.const 78) (i32.const 86) (i32.const 65) (i32.const 76) (i32.const 58) (i32.const 32) (i32.const 105) (i32.const 110) (i32.const 118) (i32.const 97) (i32.const 108) (i32.const 105) (i32.const 100) (i32.const 32) (i32.const 112) (i32.const 97) (i32.const 116) (i32.const 104)))))))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (local.set $r (\{callW "mdk_read_file_bytes_io" 2} (local.get $src) (local.get $gs)))",
  "    (if (result (ref eq)) (i32.eqz (struct.get $T_Result 0 (ref.cast (ref $T_Result) (local.get $r))))",
  "      (then (\{callW "mdk_write_file_bytes_io" 3} (local.get $dst) (ref.cast (ref $arr) (struct.get $C_Ok 1 (ref.cast (ref $C_Ok) (local.get $r)))) (local.get $gd)))",
  "      (else (local.get $r))))",
]

export
readFileBytesLines : WatCall -> List String
readFileBytesLines callW = [
  "  ;; readFileBytes : $str path -> Result String (Array Int).  1=Ok bytes / 0=Err msg.",
  "  ;; Reuses the read byte-channel but rebuilds an $arr of i31 Int bytes (0..255).",
  "  (func $mdk_read_file_bytes_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))",
  "    (local $st i32) (local $n i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (local.set $st (\{callW "mdk_read_file" 0}))",
  "    (if (result (ref eq)) (local.get $st)",
  "      (then",
  "        (local.set $b (\{callW "mdk_io_result_bytes" 1} (i32.const 0)))",
  "        (local.set $n (array.len (local.get $b)))",
  "        (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $n)))",
  "        (local.set $i (i32.const 0))",
  "        (block $d (loop $l",
  "          (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "          (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))",
  "          (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "        (struct.new $C_Ok (i32.const 0) (local.get $out)))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]

-- osEntropyBytes : Int -> Array Int.  The host fills the result channel with n random
-- bytes, or refuses a negative or oversized count with its panic text on the channel,
-- which $mdk_refused_panic writes as the E-PANIC line.  Built like readFileBytes's array.
export
osEntropyLines : WatCall -> List String
osEntropyLines callW = [
  "  ;; osEntropyBytes : Int -> Array Int.  1=n random bytes / 0=a refusal (its text on the channel).",
  "  (func $mdk_os_entropy_io (param $n i64) (result (ref eq))",
  "    (local $len i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))",
  "    (if (i32.eqz (\{callW "mdk_os_entropy" 1} (local.get $n))) (then (\{callW "mdk_refused_panic" 0})))",
  "    (local.set $b (\{callW "mdk_io_result_bytes" 1} (i32.const 0)))",
  "    (local.set $len (array.len (local.get $b)))",
  "    (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $len)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $len)))",
  "      (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (local.get $out))",
]

export
writeFileBytesLines : WatCall -> List String
writeFileBytesLines callW = [
  "  ;; writeFileBytes : $str path -> $arr bytes -> Result String Unit.  1=Ok () / 0=Err msg.",
  "  ;; Stream each element's low eight bits to the host, then commit fs.writeFileSync.",
  "  (func $mdk_write_file_bytes_io (param $path (ref $str)) (param $ba (ref $arr)) (param $g (ref eq)) (result (ref eq))",
  "    (local $st i32) (local $n i32) (local $i i32)",
  "    (\{callW "mdk_push_grant" 1} (local.get $g))",
  "    (\{callW "mdk_push_path" 1} (local.get $path))",
  "    (\{callW "mdk_write_file_reset" 0})",
  "    (local.set $n (array.len (local.get $ba)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (\{callW "mdk_write_file_push" 1} (i32.and (i32.wrap_i64 (\{callW "mdk_unbox_int" 1} (ref.as_non_null (array.get $arr (local.get $ba) (local.get $i))))) (i32.const 255)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (local.set $st (\{callW "mdk_write_file_commit" 0}))",
  "    (if (result (ref eq)) (local.get $st)",
  "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))",
  "      (else (struct.new $C_Err (i32.const 1) (\{callW "mdk_io_result_to_str" 0})))))",
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false) (mem "asciiU8arrWat" false))))
(DTypeSig false "notUtf8PrefixWat" (TyCon "String"))
(DFunDef false "notUtf8PrefixWat" () (EApp (EVar "asciiU8arrWat") (ELit (LString "EILSEQ: "))))
(DTypeSig false "notUtf8SuffixWat" (TyCon "String"))
(DFunDef false "notUtf8SuffixWat" () (EApp (EVar "asciiU8arrWat") (ELit (LString ": not valid UTF-8 (use readFileBytes for raw bytes)"))))
(DTypeSig true "ioPushPathLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioPushPathLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; push a $str's bytes to the host path buffer (reset first).")) (ELit (LString "  (func $mdk_push_path (param $s (ref $str))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    )"))))
(DTypeSig true "ioPushPathMoreLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioPushPathMoreLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; append a $str's bytes to the host path buffer (rename's second path).")) (ELit (LString "  (func $mdk_push_path_more (param $s (ref $str))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    )"))))
(DTypeSig true "ioPushGrantLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioPushGrantLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; push a grant (List String) to the host grant buffer (reset first).")) (ELit (LString "  (func $mdk_push_grant (param $g (ref eq))")) (ELit (LString "    (local $cell (ref $C_Cons)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (block $done (loop $next")) (ELit (LString "      (br_if $done (i32.eqz (ref.test (ref $C_Cons) (local.get $g))))")) (ELit (LString "      (local.set $cell (ref.cast (ref $C_Cons) (local.get $g)))")) (ELit (LString "      (local.set $b (struct.get $str $bytes (ref.cast (ref $str) (struct.get $C_Cons 1 (local.get $cell)))))")) (ELit (LString "      (local.set $n (array.len (local.get $b)))")) (ELit (LString "      (local.set $i (i32.const 0))")) (ELit (LString "      (block $d (loop $l")) (ELit (LString "        (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "        (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.const -1))"))) (ELit (LString "      (local.set $g (struct.get $C_Cons 2 (local.get $cell))) (br $next)))")) (ELit (LString "    )"))))
(DTypeSig true "ioPushGrantMoreLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioPushGrantMoreLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; append a grant to the host grant buffer (rename's second grant).")) (ELit (LString "  (func $mdk_push_grant_more (param $g (ref eq))")) (ELit (LString "    (local $cell (ref $C_Cons)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (ELit (LString "    (block $done (loop $next")) (ELit (LString "      (br_if $done (i32.eqz (ref.test (ref $C_Cons) (local.get $g))))")) (ELit (LString "      (local.set $cell (ref.cast (ref $C_Cons) (local.get $g)))")) (ELit (LString "      (local.set $b (struct.get $str $bytes (ref.cast (ref $str) (struct.get $C_Cons 1 (local.get $cell)))))")) (ELit (LString "      (local.set $n (array.len (local.get $b)))")) (ELit (LString "      (local.set $i (i32.const 0))")) (ELit (LString "      (block $d (loop $l")) (ELit (LString "        (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "        (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.const -1))"))) (ELit (LString "      (local.set $g (struct.get $C_Cons 2 (local.get $cell))) (br $next)))")) (ELit (LString "    )"))))
(DTypeSig true "ioRefusedPanicLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRefusedPanicLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; the host's refusal message (result channel) as an E-PANIC line, then trap.")) (ELit (LString "  (func $mdk_refused_panic")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_err_u8arr"))) (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "panicBannerWat"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_err_u8arr"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 10))"))) (ELit (LString "    (unreachable))")) (ELit (LString "  (func $mdk_err_u8arr (param $b (ref $u8arr))")) (ELit (LString "    (local $i i32) (local $n i32)")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    )"))))
(DTypeSig false "panicBannerWat" (TyCon "String"))
(DFunDef false "panicBannerWat" () (EApp (EVar "asciiU8arrWat") (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: ")))))
(DTypeSig true "ioResultLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioResultLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; copy the host result buffer from $off on into a fresh $u8arr, four bytes a")) (ELit (LString "  ;; host call.")) (ELit (LString "  (func $mdk_io_result_bytes (param $off i32) (result (ref $u8arr))")) (ELit (LString "    (local $n i32) (local $i i32) (local $w i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (i32.sub (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_result_len"))) (ELit (LInt 0))))) (ELit (LString ") (local.get $off)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (ELit (LString "      (if (i32.and (local.get $i) (i32.const 3))")) (ELit (LString "        (then (local.set $w (i32.shr_u (local.get $w) (i32.const 8))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (else (local.set $w (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_result_word"))) (ELit (LInt 1))))) (ELit (LString " (i32.add (local.get $off) (local.get $i))))))"))) (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $i) (local.get $w))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.get $buf))")) (ELit (LString "  ;; the host result buffer as a $str, read as UTF-8 by $mdk_u8_to_str_lossy.")) (ELit (LString "  (func $mdk_io_result_to_str (result (ref $str))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0))))")))))
(DTypeSig true "ioReadFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readFile's Err for contents that are not UTF-8: a fixed ASCII token prefix, the")) (ELit (LString "  ;; path, then a fixed ASCII suffix, byte-identical to medaka_rt.c mdk_read_file.")) (ELit (LString "  (func $mdk_str_not_utf8 (param $path (ref $str)) (result (ref $str))")) (ELit (LString "    (local $pb (ref $u8arr)) (local $pl i32) (local $pfx (ref $u8arr)) (local $sfx (ref $u8arr)) (local $out (ref $u8arr))")) (ELit (LString "    (local.set $pb (struct.get $str $bytes (local.get $path)))")) (ELit (LString "    (local.set $pl (array.len (local.get $pb)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $pfx ")) (EApp (EVar "$core.display") (EVar "notUtf8PrefixWat"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $sfx ")) (EApp (EVar "$core.display") (EVar "notUtf8SuffixWat"))) (ELit (LString ")"))) (ELit (LString "    (local.set $out (array.new $u8arr (i32.const 0) (i32.add (i32.add (array.len (local.get $pfx)) (local.get $pl)) (array.len (local.get $sfx)))))")) (ELit (LString "    (array.copy $u8arr $u8arr (local.get $out) (i32.const 0) (local.get $pfx) (i32.const 0) (array.len (local.get $pfx)))")) (ELit (LString "    (array.copy $u8arr $u8arr (local.get $out) (array.len (local.get $pfx)) (local.get $pb) (i32.const 0) (local.get $pl))")) (ELit (LString "    (array.copy $u8arr $u8arr (local.get $out) (i32.add (array.len (local.get $pfx)) (local.get $pl)) (local.get $sfx) (i32.const 0) (array.len (local.get $sfx)))")) (ELit (LString "    (struct.new $str (i32.add (i32.add (array.len (local.get $pfx)) (struct.get $str $cp_count (local.get $path))) (array.len (local.get $sfx))) (local.get $out)))")) (ELit (LString "  ;; readFile : $str path -> Result String String.  1=Ok contents / 0=Err message.")) (ELit (LString "  ;; Contents that are not UTF-8 are an Err naming the path (medaka_rt.c mdk_read_file).")) (ELit (LString "  (func $mdk_read_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $st i32) (local $buf (ref $u8arr)) (local $c i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $st (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_file"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (i32.eqz (local.get $st))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $buf (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $c (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_utf8_valid_count"))) (ELit (LInt 1))))) (ELit (LString " (local.get $buf)))"))) (ELit (LString "    (if (result (ref eq)) (i32.ge_s (local.get $c) (i32.const 0))")) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (struct.new $str (local.get $c) (local.get $buf))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_not_utf8"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))))))")))))
(DTypeSig true "readJobRuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "readJobRuntimeLines" () (EListLit (ELit (LString "  (func $mdk_read_job_take (param $job (ref eq)) (result (ref eq))")) (ELit (LString "    (local $cell (ref $refbox)) (local $held (ref eq))")) (ELit (LString "    (local.set $cell (ref.cast (ref $refbox) (local.get $job)))")) (ELit (LString "    (local.set $held (struct.get $refbox 0 (local.get $cell)))")) (ELit (LString "    (struct.new $C_Some (i32.const 0)")) (ELit (LString "      (if (result (ref eq)) (ref.test (ref i31) (local.get $held))")) (ELit (LString "        (then (struct.new $C_Err (i32.const 1)")) (ELit (LString "          (if (result (ref $str)) (i32.eqz (i31.get_u (ref.cast (ref i31) (local.get $held))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "            (then ")) (EApp (EVar "$core.display") (EApp (EVar "asciiStrWat") (ELit (LString "EINVAL: the result of the read was taken before"))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "            (else ")) (EApp (EVar "$core.display") (EApp (EVar "asciiStrWat") (ELit (LString "ECANCELED: the read was cancelled"))))) (ELit (LString "))))"))) (ELit (LString "        (else")) (ELit (LString "          (struct.set $refbox 0 (local.get $cell) (ref.i31 (i32.const 0)))")) (ELit (LString "          (local.get $held)))))")) (ELit (LString "  (func $mdk_read_job_cancel (param $job (ref eq)) (result (ref eq))")) (ELit (LString "    (struct.set $refbox 0 (ref.cast (ref $refbox) (local.get $job)) (ref.i31 (i32.const 1)))")) (ELit (LString "    (ref.i31 (i32.const 1)))"))))
(DTypeSig false "asciiStrWat" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asciiStrWat" ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(struct.new $str (i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "s"))))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EVar "asciiU8arrWat") (EVar "s")))) (ELit (LString ")"))))
(DTypeSig true "ioFetchTextLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioFetchTextLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; fetchText : $str url -> grant -> Result String String.  1=Ok body / 0=Err message.")) (ELit (LString "  ;; The host import answers with a promise, so under JSPI the guest suspends in the call.")) (ELit (LString "  (func $mdk_fetch_text_io (param $url (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $url))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_fetch_text"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioPathPresenceLines" (TyFun (TyCon "String") (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ioPathPresenceLines" ((PVar "symbol") (PVar "callW")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ;; ")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString " : $str path -> Bool (i31 ordinal: False=0 / True=1); 2 = refused."))) (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString "_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))"))) (ELit (LString "    (local $r i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $r (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (EVar "symbol")) (ELit (LInt 0))))) (ELit (LString "))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i32.eq (local.get $r) (i32.const 2)) (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_refused_panic"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "    (ref.i31 (local.get $r)))"))))
(DTypeSig true "ioCanonicalizeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioCanonicalizeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; canonicalizePath : $str path -> Result String String.  1=Ok path / 0=Err message.")) (ELit (LString "  (func $mdk_canonicalize_path_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_canonicalize_path"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioWriteFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioWriteFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; writeFile : $str path -> $str contents -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  ;; The contents' bytes stream to the host's write buffer, as writeFileBytes streams its array.")) (ELit (LString "  (func $mdk_write_file_io (param $path (ref $str)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioWriteFileModeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioWriteFileModeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; writeFileMode : $str path -> Int mode -> $str contents -> Result String Unit.")) (ELit (LString "  ;; 1=Ok () / 0=Err msg.  The contents stream to the host's write buffer; the host sets")) (ELit (LString "  ;; the file's mode before the first byte is written.")) (ELit (LString "  (func $mdk_write_file_mode_io (param $path (ref $str)) (param $mode (ref eq)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_mode"))) (ELit (LInt 1))))) (ELit (LString " (i32.wrap_i64 ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $mode))))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioAppendFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioAppendFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; appendFile : $str path -> $str contents -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  ;; The contents' bytes stream to the host's write buffer; the host appends them.")) (ELit (LString "  (func $mdk_append_file_io (param $path (ref $str)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_append_file"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioRenameLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRenameLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; rename : $str src -> $str dst -> src grant -> dst grant -> Result String Unit.")) (ELit (LString "  ;; The grants share the grant channel (-2 ends the first), the paths the path channel;")) (ELit (LString "  ;; the host splits the path buffer at the source's byte length.")) (ELit (LString "  (func $mdk_rename_io (param $src (ref $str)) (param $dst (ref $str)) (param $gs (ref eq)) (param $gd (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $gs))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.const -2))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant_more"))) (ELit (LInt 1))))) (ELit (LString " (local.get $gd))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $src))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path_more"))) (ELit (LInt 1))))) (ELit (LString " (local.get $dst))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_rename"))) (ELit (LInt 1))))) (ELit (LString " (array.len (struct.get $str $bytes (local.get $src))))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioListDirLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioListDirLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; listDir : $str path -> Result String (List String).  The host answers each entry's")) (ELit (LString "  ;; name followed by a NUL byte; the list is built from the last entry back.")) (ELit (LString "  (func $mdk_list_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $buf (ref $u8arr)) (local $name (ref $u8arr)) (local $acc (ref eq))")) (ELit (LString "    (local $pos i32) (local $end i32) (local $k i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i32.eqz (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_list_dir"))) (ELit (LInt 0))))) (ELit (LString "))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $buf (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (ELit (LString "    (local.set $acc (ref.i31 (i32.const 1)))")) (ELit (LString "    (local.set $pos (array.len (local.get $buf)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.le_s (local.get $pos) (i32.const 0)))")) (ELit (LString "      (local.set $end (i32.sub (local.get $pos) (i32.const 1)))")) (ELit (LString "      (local.set $k (local.get $end))")) (ELit (LString "      (block $s (loop $m")) (ELit (LString "        (br_if $s (i32.eqz (local.get $k)))")) (ELit (LString "        (br_if $s (i32.eqz (array.get_u $u8arr (local.get $buf) (i32.sub (local.get $k) (i32.const 1)))))")) (ELit (LString "        (local.set $k (i32.sub (local.get $k) (i32.const 1))) (br $m)))")) (ELit (LString "      (local.set $name (array.new $u8arr (i32.const 0) (i32.sub (local.get $end) (local.get $k))))")) (ELit (LString "      (array.copy $u8arr $u8arr (local.get $name) (i32.const 0) (local.get $buf) (local.get $k) (i32.sub (local.get $end) (local.get $k)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $acc (struct.new $C_Cons (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString " (local.get $name)) (local.get $acc)))"))) (ELit (LString "      (local.set $pos (local.get $k)) (br $l)))")) (ELit (LString "    (struct.new $C_Ok (i32.const 0) (local.get $acc)))"))))
(DTypeSig true "ioStatFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioStatFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; statFile : $str path -> Result String (Int, Bool, Bool, Float): size, isDir, isFile,")) (ELit (LString "  ;; mtime in seconds.  The host answers each field of the stat it took as an f64.")) (ELit (LString "  (func $mdk_stat_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_file"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0)")) (ELit (LString "        (struct.new $C_Tup4 (i32.const 0)")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "          (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.trunc_f64_s ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "          (ref.i31 (i32.trunc_f64_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 1))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "          (ref.i31 (i32.trunc_f64_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 2))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "          (struct.new $float (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 3))))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioCreatePrivateEntryLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioCreatePrivateEntryLines" ((PVar "callW")) (EListLit (ELit (LString "  (func $mdk_create_private_entry_io (param $path (ref $str)) (param $directory (ref eq)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $status i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $status (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_create_private_entry"))) (ELit (LInt 1))))) (ELit (LString " (i31.get_u (ref.cast (ref i31) (local.get $directory)))))"))) (ELit (LString "    (if (result (ref eq)) (i32.eqz (local.get $status))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.eq (local.get $status) (i32.const 1)))))))"))))
(DTypeSig true "ioMakeDirLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioMakeDirLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; makeDir : $str path -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_make_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_make_dir"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioRemoveFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRemoveFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; removeFile : $str path -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_remove_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_remove_file"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioRemoveDirLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRemoveDirLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; removeDir : $str path -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_remove_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_remove_dir"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioFsyncLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioFsyncLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; fsync : $str path -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_fsync_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_fsync"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioFileModeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioFileModeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; fileMode : $str path -> Result String Int: the permission bits, 0 to 4095.  The host")) (ELit (LString "  ;; takes the stat that statFile takes and answers its mode field, field 4.")) (ELit (LString "  (func $mdk_file_mode_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_file_mode"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0)")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.trunc_f64_s ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 4))))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioIsSymlinkLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioIsSymlinkLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; isSymlink : $str path -> Result String Bool.  The host answers 2=Ok True / 1=Ok False")) (ELit (LString "  ;; / 0=Err msg, judging the entry itself and never following a link.")) (ELit (LString "  (func $mdk_is_symlink_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $status i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $status (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_is_symlink"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (result (ref eq)) (i32.eqz (local.get $status))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.eq (local.get $status) (i32.const 2)))))))"))))
(DTypeSig true "ioSetFileModeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioSetFileModeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; setFileMode : $str path -> Int mode -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_set_file_mode_io (param $path (ref $str)) (param $mode (ref eq)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_set_file_mode"))) (ELit (LInt 1))))) (ELit (LString " (i32.wrap_i64 ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $mode))))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioMakeTempDirLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioMakeTempDirLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; makeTempDir : $str prefix -> Result String String.  1=Ok the new directory's path on")) (ELit (LString "  ;; the result channel / 0=Err msg.")) (ELit (LString "  (func $mdk_make_temp_dir_io (param $prefix (ref $str)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $prefix))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_make_temp_dir"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioReadLinkLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadLinkLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readLink : $str path -> Result String String.  1=Ok the link's text / 0=Err message.")) (ELit (LString "  (func $mdk_read_link_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_link"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioCreateSymlinkLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioCreateSymlinkLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; createSymlink : $str target -> $str path -> path grant -> Result String Unit.  Both")) (ELit (LString "  ;; strings go on the path channel, the target first; the host splits the buffer at the")) (ELit (LString "  ;; target's byte length.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_create_symlink_io (param $target (ref $str)) (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $target))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path_more"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_create_symlink"))) (ELit (LInt 1))))) (ELit (LString " (array.len (struct.get $str $bytes (local.get $target))))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioSetModifiedTimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioSetModifiedTimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; setModifiedTime : $str path -> f64 seconds -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_set_modified_time_io (param $path (ref $str)) (param $t f64) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_set_modified_time"))) (ELit (LInt 1))))) (ELit (LString " (local.get $t))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioGetEnvLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioGetEnvLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; getEnv : $str name -> Option String.  1=Some value / 0=None.")) (ELit (LString "  (func $mdk_get_env_io (param $name (ref $str)) (result (ref eq))")) (ELit (LString "    (local $st i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $name))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $st (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_get_env"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (result (ref eq)) (local.get $st)")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Some (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (ref.i31 (i32.const 1)))))"))))
(DTypeSig true "ioReadLineLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadLineLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readLine : Unit -> String.  The host answers 1 with a line (its newline")) (ELit (LString "  ;; stripped) on the result channel, or 0 at end of input, where the channel is empty.")) (ELit (LString "  (func $mdk_read_line_io (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (drop (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_line"))) (ELit (LInt 0))))) (ELit (LString "))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "  ;; readLineOpt : Unit -> Option String.  0 is None.")) (ELit (LString "  (func $mdk_read_line_opt_io (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_line"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Some (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (ref.i31 (i32.const 1)))))"))))
(DTypeSig true "ioReadAllLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadAllLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readAll : Unit -> String.  The rest of the host's stdin buffer.")) (ELit (LString "  (func $mdk_read_all_io (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_all"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString "))")))))
(DTypeSig true "ioReadAllBytesLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadAllBytesLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readAllBytes : Unit -> Array Int.  The rest of the host's stdin buffer, undecoded.")) (ELit (LString "  (func $mdk_read_all_bytes_io (result (ref eq))")) (ELit (LString "    (local $len i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_all"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $b (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (ELit (LString "    (local.set $len (array.len (local.get $b)))")) (ELit (LString "    (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $len)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $len)))")) (ELit (LString "      (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.get $out))"))))
(DTypeSig true "ioReadExactlyLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadExactlyLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readExactly : Int -> Option String.  1=Some the n bytes / 0=None (end of input")) (ELit (LString "  ;; or a short read, whose bytes the host has consumed).")) (ELit (LString "  (func $mdk_read_exactly_io (param $n i64) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_exactly"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Some (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (ref.i31 (i32.const 1)))))"))))
(DTypeSig true "ioExecutablePathLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioExecutablePathLines" ((PVar "callW")) (EListLit (ELit (LString "  (func $mdk_executable_path_io (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (drop (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_executable_path"))) (ELit (LInt 0))))) (ELit (LString "))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString "))")))))
(DTypeSig true "ioArgsLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioArgsLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; build a $str from the i-th host arg (mdk_arg_len(i) + mdk_arg_byte(i,j)).")) (ELit (LString "  (func $mdk_arg_to_str (param $idx i32) (result (ref $str))")) (ELit (LString "    (local $n i32) (local $j i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_arg_len"))) (ELit (LInt 1))))) (ELit (LString " (local.get $idx)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (local.set $j (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $j) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $j) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_arg_byte"))) (ELit (LInt 2))))) (ELit (LString " (local.get $idx) (local.get $j)))"))) (ELit (LString "      (local.set $j (i32.add (local.get $j) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString " (local.get $buf)))"))) (ELit (LString "  ;; args : Unit -> List String.  Fold a Cons chain right-to-left ending in Nil.")) (ELit (LString "  (func $mdk_args_io (result (ref eq))")) (ELit (LString "    (local $c i32) (local $i i32) (local $acc (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $c (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_args_count"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (local.set $acc (ref.i31 (i32.const 1)))")) (ELit (LString "    (local.set $i (i32.sub (local.get $c) (i32.const 1)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.lt_s (local.get $i) (i32.const 0)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $acc (struct.new $C_Cons (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_arg_to_str"))) (ELit (LInt 1))))) (ELit (LString " (local.get $i)) (local.get $acc)))"))) (ELit (LString "      (local.set $i (i32.sub (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.get $acc))"))))
(DTypeSig true "copyFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "copyFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; copyFile : src path -> dst path -> src grant -> dst grant -> Result String Unit.")) (ELit (LString "  ;; A NUL in the destination is refused with the host's EINVAL text before the source is")) (ELit (LString "  ;; granted or read, the order every other engine takes; a NUL in the source is refused")) (ELit (LString "  ;; by the host at the read.")) (ELit (LString "  (func $mdk_copy_file_io (param $src (ref $str)) (param $dst (ref $str)) (param $gs (ref eq)) (param $gd (ref eq)) (result (ref eq))")) (ELit (LString "    (local $r (ref eq)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $dst)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (ELit (LString "      (if (i32.eqz (array.get_u $u8arr (local.get $b) (local.get $i)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (then (return (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString ""))) (ELit (LString "          (array.new_fixed $u8arr 20 (i32.const 69) (i32.const 73) (i32.const 78) (i32.const 86) (i32.const 65) (i32.const 76) (i32.const 58) (i32.const 32) (i32.const 105) (i32.const 110) (i32.const 118) (i32.const 97) (i32.const 108) (i32.const 105) (i32.const 100) (i32.const 32) (i32.const 112) (i32.const 97) (i32.const 116) (i32.const 104)))))))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $r (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_file_bytes_io"))) (ELit (LInt 2))))) (ELit (LString " (local.get $src) (local.get $gs)))"))) (ELit (LString "    (if (result (ref eq)) (i32.eqz (struct.get $T_Result 0 (ref.cast (ref $T_Result) (local.get $r))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_bytes_io"))) (ELit (LInt 3))))) (ELit (LString " (local.get $dst) (ref.cast (ref $arr) (struct.get $C_Ok 1 (ref.cast (ref $C_Ok) (local.get $r)))) (local.get $gd)))"))) (ELit (LString "      (else (local.get $r))))"))))
(DTypeSig true "readFileBytesLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "readFileBytesLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readFileBytes : $str path -> Result String (Array Int).  1=Ok bytes / 0=Err msg.")) (ELit (LString "  ;; Reuses the read byte-channel but rebuilds an $arr of i31 Int bytes (0..255).")) (ELit (LString "  (func $mdk_read_file_bytes_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $st i32) (local $n i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $st (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_file"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (result (ref eq)) (local.get $st)")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $b (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (ELit (LString "        (local.set $n (array.len (local.get $b)))")) (ELit (LString "        (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $n)))")) (ELit (LString "        (local.set $i (i32.const 0))")) (ELit (LString "        (block $d (loop $l")) (ELit (LString "          (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (ELit (LString "          (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))")) (ELit (LString "          (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "        (struct.new $C_Ok (i32.const 0) (local.get $out)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "osEntropyLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "osEntropyLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; osEntropyBytes : Int -> Array Int.  1=n random bytes / 0=a refusal (its text on the channel).")) (ELit (LString "  (func $mdk_os_entropy_io (param $n i64) (result (ref eq))")) (ELit (LString "    (local $len i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i32.eqz (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_os_entropy"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n))) (then ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_refused_panic"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $b (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (ELit (LString "    (local.set $len (array.len (local.get $b)))")) (ELit (LString "    (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $len)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $len)))")) (ELit (LString "      (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.get $out))"))))
(DTypeSig true "writeFileBytesLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "writeFileBytesLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; writeFileBytes : $str path -> $arr bytes -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  ;; Stream each element's low eight bits to the host, then commit fs.writeFileSync.")) (ELit (LString "  (func $mdk_write_file_bytes_io (param $path (ref $str)) (param $ba (ref $arr)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $st i32) (local $n i32) (local $i i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $n (array.len (local.get $ba)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.and (i32.wrap_i64 ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (ref.as_non_null (array.get $arr (local.get $ba) (local.get $i))))) (i32.const 255)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $st (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_commit"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (result (ref eq)) (local.get $st)")) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false) (mem "asciiU8arrWat" false))))
(DTypeSig false "notUtf8PrefixWat" (TyCon "String"))
(DFunDef false "notUtf8PrefixWat" () (EApp (EVar "asciiU8arrWat") (ELit (LString "EILSEQ: "))))
(DTypeSig false "notUtf8SuffixWat" (TyCon "String"))
(DFunDef false "notUtf8SuffixWat" () (EApp (EVar "asciiU8arrWat") (ELit (LString ": not valid UTF-8 (use readFileBytes for raw bytes)"))))
(DTypeSig true "ioPushPathLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioPushPathLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; push a $str's bytes to the host path buffer (reset first).")) (ELit (LString "  (func $mdk_push_path (param $s (ref $str))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    )"))))
(DTypeSig true "ioPushPathMoreLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioPushPathMoreLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; append a $str's bytes to the host path buffer (rename's second path).")) (ELit (LString "  (func $mdk_push_path_more (param $s (ref $str))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    )"))))
(DTypeSig true "ioPushGrantLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioPushGrantLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; push a grant (List String) to the host grant buffer (reset first).")) (ELit (LString "  (func $mdk_push_grant (param $g (ref eq))")) (ELit (LString "    (local $cell (ref $C_Cons)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (block $done (loop $next")) (ELit (LString "      (br_if $done (i32.eqz (ref.test (ref $C_Cons) (local.get $g))))")) (ELit (LString "      (local.set $cell (ref.cast (ref $C_Cons) (local.get $g)))")) (ELit (LString "      (local.set $b (struct.get $str $bytes (ref.cast (ref $str) (struct.get $C_Cons 1 (local.get $cell)))))")) (ELit (LString "      (local.set $n (array.len (local.get $b)))")) (ELit (LString "      (local.set $i (i32.const 0))")) (ELit (LString "      (block $d (loop $l")) (ELit (LString "        (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "        (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.const -1))"))) (ELit (LString "      (local.set $g (struct.get $C_Cons 2 (local.get $cell))) (br $next)))")) (ELit (LString "    )"))))
(DTypeSig true "ioPushGrantMoreLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioPushGrantMoreLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; append a grant to the host grant buffer (rename's second grant).")) (ELit (LString "  (func $mdk_push_grant_more (param $g (ref eq))")) (ELit (LString "    (local $cell (ref $C_Cons)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (ELit (LString "    (block $done (loop $next")) (ELit (LString "      (br_if $done (i32.eqz (ref.test (ref $C_Cons) (local.get $g))))")) (ELit (LString "      (local.set $cell (ref.cast (ref $C_Cons) (local.get $g)))")) (ELit (LString "      (local.set $b (struct.get $str $bytes (ref.cast (ref $str) (struct.get $C_Cons 1 (local.get $cell)))))")) (ELit (LString "      (local.set $n (array.len (local.get $b)))")) (ELit (LString "      (local.set $i (i32.const 0))")) (ELit (LString "      (block $d (loop $l")) (ELit (LString "        (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "        (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.const -1))"))) (ELit (LString "      (local.set $g (struct.get $C_Cons 2 (local.get $cell))) (br $next)))")) (ELit (LString "    )"))))
(DTypeSig true "ioRefusedPanicLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRefusedPanicLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; the host's refusal message (result channel) as an E-PANIC line, then trap.")) (ELit (LString "  (func $mdk_refused_panic")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_err_u8arr"))) (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "panicBannerWat"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_err_u8arr"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 10))"))) (ELit (LString "    (unreachable))")) (ELit (LString "  (func $mdk_err_u8arr (param $b (ref $u8arr))")) (ELit (LString "    (local $i i32) (local $n i32)")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    )"))))
(DTypeSig false "panicBannerWat" (TyCon "String"))
(DFunDef false "panicBannerWat" () (EApp (EVar "asciiU8arrWat") (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: ")))))
(DTypeSig true "ioResultLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioResultLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; copy the host result buffer from $off on into a fresh $u8arr, four bytes a")) (ELit (LString "  ;; host call.")) (ELit (LString "  (func $mdk_io_result_bytes (param $off i32) (result (ref $u8arr))")) (ELit (LString "    (local $n i32) (local $i i32) (local $w i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (i32.sub (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_result_len"))) (ELit (LInt 0))))) (ELit (LString ") (local.get $off)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (ELit (LString "      (if (i32.and (local.get $i) (i32.const 3))")) (ELit (LString "        (then (local.set $w (i32.shr_u (local.get $w) (i32.const 8))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (else (local.set $w (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_result_word"))) (ELit (LInt 1))))) (ELit (LString " (i32.add (local.get $off) (local.get $i))))))"))) (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $i) (local.get $w))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.get $buf))")) (ELit (LString "  ;; the host result buffer as a $str, read as UTF-8 by $mdk_u8_to_str_lossy.")) (ELit (LString "  (func $mdk_io_result_to_str (result (ref $str))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0))))")))))
(DTypeSig true "ioReadFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readFile's Err for contents that are not UTF-8: a fixed ASCII token prefix, the")) (ELit (LString "  ;; path, then a fixed ASCII suffix, byte-identical to medaka_rt.c mdk_read_file.")) (ELit (LString "  (func $mdk_str_not_utf8 (param $path (ref $str)) (result (ref $str))")) (ELit (LString "    (local $pb (ref $u8arr)) (local $pl i32) (local $pfx (ref $u8arr)) (local $sfx (ref $u8arr)) (local $out (ref $u8arr))")) (ELit (LString "    (local.set $pb (struct.get $str $bytes (local.get $path)))")) (ELit (LString "    (local.set $pl (array.len (local.get $pb)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $pfx ")) (EApp (EVar "$core.display") (EVar "notUtf8PrefixWat"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $sfx ")) (EApp (EVar "$core.display") (EVar "notUtf8SuffixWat"))) (ELit (LString ")"))) (ELit (LString "    (local.set $out (array.new $u8arr (i32.const 0) (i32.add (i32.add (array.len (local.get $pfx)) (local.get $pl)) (array.len (local.get $sfx)))))")) (ELit (LString "    (array.copy $u8arr $u8arr (local.get $out) (i32.const 0) (local.get $pfx) (i32.const 0) (array.len (local.get $pfx)))")) (ELit (LString "    (array.copy $u8arr $u8arr (local.get $out) (array.len (local.get $pfx)) (local.get $pb) (i32.const 0) (local.get $pl))")) (ELit (LString "    (array.copy $u8arr $u8arr (local.get $out) (i32.add (array.len (local.get $pfx)) (local.get $pl)) (local.get $sfx) (i32.const 0) (array.len (local.get $sfx)))")) (ELit (LString "    (struct.new $str (i32.add (i32.add (array.len (local.get $pfx)) (struct.get $str $cp_count (local.get $path))) (array.len (local.get $sfx))) (local.get $out)))")) (ELit (LString "  ;; readFile : $str path -> Result String String.  1=Ok contents / 0=Err message.")) (ELit (LString "  ;; Contents that are not UTF-8 are an Err naming the path (medaka_rt.c mdk_read_file).")) (ELit (LString "  (func $mdk_read_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $st i32) (local $buf (ref $u8arr)) (local $c i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $st (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_file"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (i32.eqz (local.get $st))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $buf (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $c (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_utf8_valid_count"))) (ELit (LInt 1))))) (ELit (LString " (local.get $buf)))"))) (ELit (LString "    (if (result (ref eq)) (i32.ge_s (local.get $c) (i32.const 0))")) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (struct.new $str (local.get $c) (local.get $buf))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_not_utf8"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))))))")))))
(DTypeSig true "readJobRuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "readJobRuntimeLines" () (EListLit (ELit (LString "  (func $mdk_read_job_take (param $job (ref eq)) (result (ref eq))")) (ELit (LString "    (local $cell (ref $refbox)) (local $held (ref eq))")) (ELit (LString "    (local.set $cell (ref.cast (ref $refbox) (local.get $job)))")) (ELit (LString "    (local.set $held (struct.get $refbox 0 (local.get $cell)))")) (ELit (LString "    (struct.new $C_Some (i32.const 0)")) (ELit (LString "      (if (result (ref eq)) (ref.test (ref i31) (local.get $held))")) (ELit (LString "        (then (struct.new $C_Err (i32.const 1)")) (ELit (LString "          (if (result (ref $str)) (i32.eqz (i31.get_u (ref.cast (ref i31) (local.get $held))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "            (then ")) (EApp (EVar "$core.display") (EApp (EVar "asciiStrWat") (ELit (LString "EINVAL: the result of the read was taken before"))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "            (else ")) (EApp (EVar "$core.display") (EApp (EVar "asciiStrWat") (ELit (LString "ECANCELED: the read was cancelled"))))) (ELit (LString "))))"))) (ELit (LString "        (else")) (ELit (LString "          (struct.set $refbox 0 (local.get $cell) (ref.i31 (i32.const 0)))")) (ELit (LString "          (local.get $held)))))")) (ELit (LString "  (func $mdk_read_job_cancel (param $job (ref eq)) (result (ref eq))")) (ELit (LString "    (struct.set $refbox 0 (ref.cast (ref $refbox) (local.get $job)) (ref.i31 (i32.const 1)))")) (ELit (LString "    (ref.i31 (i32.const 1)))"))))
(DTypeSig false "asciiStrWat" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asciiStrWat" ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(struct.new $str (i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "s"))))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EVar "asciiU8arrWat") (EVar "s")))) (ELit (LString ")"))))
(DTypeSig true "ioFetchTextLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioFetchTextLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; fetchText : $str url -> grant -> Result String String.  1=Ok body / 0=Err message.")) (ELit (LString "  ;; The host import answers with a promise, so under JSPI the guest suspends in the call.")) (ELit (LString "  (func $mdk_fetch_text_io (param $url (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $url))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_fetch_text"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioPathPresenceLines" (TyFun (TyCon "String") (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ioPathPresenceLines" ((PVar "symbol") (PVar "callW")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ;; ")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString " : $str path -> Bool (i31 ordinal: False=0 / True=1); 2 = refused."))) (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString "_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))"))) (ELit (LString "    (local $r i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $r (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (EVar "symbol")) (ELit (LInt 0))))) (ELit (LString "))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i32.eq (local.get $r) (i32.const 2)) (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_refused_panic"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "    (ref.i31 (local.get $r)))"))))
(DTypeSig true "ioCanonicalizeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioCanonicalizeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; canonicalizePath : $str path -> Result String String.  1=Ok path / 0=Err message.")) (ELit (LString "  (func $mdk_canonicalize_path_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_canonicalize_path"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioWriteFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioWriteFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; writeFile : $str path -> $str contents -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  ;; The contents' bytes stream to the host's write buffer, as writeFileBytes streams its array.")) (ELit (LString "  (func $mdk_write_file_io (param $path (ref $str)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioWriteFileModeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioWriteFileModeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; writeFileMode : $str path -> Int mode -> $str contents -> Result String Unit.")) (ELit (LString "  ;; 1=Ok () / 0=Err msg.  The contents stream to the host's write buffer; the host sets")) (ELit (LString "  ;; the file's mode before the first byte is written.")) (ELit (LString "  (func $mdk_write_file_mode_io (param $path (ref $str)) (param $mode (ref eq)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_mode"))) (ELit (LInt 1))))) (ELit (LString " (i32.wrap_i64 ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $mode))))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioAppendFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioAppendFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; appendFile : $str path -> $str contents -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  ;; The contents' bytes stream to the host's write buffer; the host appends them.")) (ELit (LString "  (func $mdk_append_file_io (param $path (ref $str)) (param $s (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_append_file"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioRenameLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRenameLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; rename : $str src -> $str dst -> src grant -> dst grant -> Result String Unit.")) (ELit (LString "  ;; The grants share the grant channel (-2 ends the first), the paths the path channel;")) (ELit (LString "  ;; the host splits the path buffer at the source's byte length.")) (ELit (LString "  (func $mdk_rename_io (param $src (ref $str)) (param $dst (ref $str)) (param $gs (ref eq)) (param $gd (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $gs))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_grant_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.const -2))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant_more"))) (ELit (LInt 1))))) (ELit (LString " (local.get $gd))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $src))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path_more"))) (ELit (LInt 1))))) (ELit (LString " (local.get $dst))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_rename"))) (ELit (LInt 1))))) (ELit (LString " (array.len (struct.get $str $bytes (local.get $src))))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioListDirLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioListDirLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; listDir : $str path -> Result String (List String).  The host answers each entry's")) (ELit (LString "  ;; name followed by a NUL byte; the list is built from the last entry back.")) (ELit (LString "  (func $mdk_list_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $buf (ref $u8arr)) (local $name (ref $u8arr)) (local $acc (ref eq))")) (ELit (LString "    (local $pos i32) (local $end i32) (local $k i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i32.eqz (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_list_dir"))) (ELit (LInt 0))))) (ELit (LString "))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $buf (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (ELit (LString "    (local.set $acc (ref.i31 (i32.const 1)))")) (ELit (LString "    (local.set $pos (array.len (local.get $buf)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.le_s (local.get $pos) (i32.const 0)))")) (ELit (LString "      (local.set $end (i32.sub (local.get $pos) (i32.const 1)))")) (ELit (LString "      (local.set $k (local.get $end))")) (ELit (LString "      (block $s (loop $m")) (ELit (LString "        (br_if $s (i32.eqz (local.get $k)))")) (ELit (LString "        (br_if $s (i32.eqz (array.get_u $u8arr (local.get $buf) (i32.sub (local.get $k) (i32.const 1)))))")) (ELit (LString "        (local.set $k (i32.sub (local.get $k) (i32.const 1))) (br $m)))")) (ELit (LString "      (local.set $name (array.new $u8arr (i32.const 0) (i32.sub (local.get $end) (local.get $k))))")) (ELit (LString "      (array.copy $u8arr $u8arr (local.get $name) (i32.const 0) (local.get $buf) (local.get $k) (i32.sub (local.get $end) (local.get $k)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $acc (struct.new $C_Cons (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString " (local.get $name)) (local.get $acc)))"))) (ELit (LString "      (local.set $pos (local.get $k)) (br $l)))")) (ELit (LString "    (struct.new $C_Ok (i32.const 0) (local.get $acc)))"))))
(DTypeSig true "ioStatFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioStatFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; statFile : $str path -> Result String (Int, Bool, Bool, Float): size, isDir, isFile,")) (ELit (LString "  ;; mtime in seconds.  The host answers each field of the stat it took as an f64.")) (ELit (LString "  (func $mdk_stat_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_file"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0)")) (ELit (LString "        (struct.new $C_Tup4 (i32.const 0)")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "          (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.trunc_f64_s ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "          (ref.i31 (i32.trunc_f64_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 1))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "          (ref.i31 (i32.trunc_f64_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 2))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "          (struct.new $float (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 3))))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioCreatePrivateEntryLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioCreatePrivateEntryLines" ((PVar "callW")) (EListLit (ELit (LString "  (func $mdk_create_private_entry_io (param $path (ref $str)) (param $directory (ref eq)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $status i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $status (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_create_private_entry"))) (ELit (LInt 1))))) (ELit (LString " (i31.get_u (ref.cast (ref i31) (local.get $directory)))))"))) (ELit (LString "    (if (result (ref eq)) (i32.eqz (local.get $status))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.eq (local.get $status) (i32.const 1)))))))"))))
(DTypeSig true "ioMakeDirLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioMakeDirLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; makeDir : $str path -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_make_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_make_dir"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioRemoveFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRemoveFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; removeFile : $str path -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_remove_file_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_remove_file"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioRemoveDirLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRemoveDirLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; removeDir : $str path -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_remove_dir_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_remove_dir"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioFsyncLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioFsyncLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; fsync : $str path -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_fsync_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_fsync"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioFileModeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioFileModeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; fileMode : $str path -> Result String Int: the permission bits, 0 to 4095.  The host")) (ELit (LString "  ;; takes the stat that statFile takes and answers its mode field, field 4.")) (ELit (LString "  (func $mdk_file_mode_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_file_mode"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0)")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.trunc_f64_s ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_stat_field"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 4))))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioIsSymlinkLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioIsSymlinkLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; isSymlink : $str path -> Result String Bool.  The host answers 2=Ok True / 1=Ok False")) (ELit (LString "  ;; / 0=Err msg, judging the entry itself and never following a link.")) (ELit (LString "  (func $mdk_is_symlink_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $status i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $status (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_is_symlink"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (result (ref eq)) (i32.eqz (local.get $status))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.eq (local.get $status) (i32.const 2)))))))"))))
(DTypeSig true "ioSetFileModeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioSetFileModeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; setFileMode : $str path -> Int mode -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_set_file_mode_io (param $path (ref $str)) (param $mode (ref eq)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_set_file_mode"))) (ELit (LInt 1))))) (ELit (LString " (i32.wrap_i64 ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $mode))))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioMakeTempDirLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioMakeTempDirLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; makeTempDir : $str prefix -> Result String String.  1=Ok the new directory's path on")) (ELit (LString "  ;; the result channel / 0=Err msg.")) (ELit (LString "  (func $mdk_make_temp_dir_io (param $prefix (ref $str)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $prefix))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_make_temp_dir"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioReadLinkLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadLinkLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readLink : $str path -> Result String String.  1=Ok the link's text / 0=Err message.")) (ELit (LString "  (func $mdk_read_link_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_link"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioCreateSymlinkLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioCreateSymlinkLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; createSymlink : $str target -> $str path -> path grant -> Result String Unit.  Both")) (ELit (LString "  ;; strings go on the path channel, the target first; the host splits the buffer at the")) (ELit (LString "  ;; target's byte length.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_create_symlink_io (param $target (ref $str)) (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $target))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path_more"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_create_symlink"))) (ELit (LInt 1))))) (ELit (LString " (array.len (struct.get $str $bytes (local.get $target))))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioSetModifiedTimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioSetModifiedTimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; setModifiedTime : $str path -> f64 seconds -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  (func $mdk_set_modified_time_io (param $path (ref $str)) (param $t f64) (param $g (ref eq)) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_set_modified_time"))) (ELit (LInt 1))))) (ELit (LString " (local.get $t))"))) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "ioGetEnvLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioGetEnvLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; getEnv : $str name -> Option String.  1=Some value / 0=None.")) (ELit (LString "  (func $mdk_get_env_io (param $name (ref $str)) (result (ref eq))")) (ELit (LString "    (local $st i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $name))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $st (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_get_env"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (result (ref eq)) (local.get $st)")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Some (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (ref.i31 (i32.const 1)))))"))))
(DTypeSig true "ioReadLineLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadLineLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readLine : Unit -> String.  The host answers 1 with a line (its newline")) (ELit (LString "  ;; stripped) on the result channel, or 0 at end of input, where the channel is empty.")) (ELit (LString "  (func $mdk_read_line_io (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (drop (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_line"))) (ELit (LInt 0))))) (ELit (LString "))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "  ;; readLineOpt : Unit -> Option String.  0 is None.")) (ELit (LString "  (func $mdk_read_line_opt_io (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_line"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Some (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (ref.i31 (i32.const 1)))))"))))
(DTypeSig true "ioReadAllLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadAllLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readAll : Unit -> String.  The rest of the host's stdin buffer.")) (ELit (LString "  (func $mdk_read_all_io (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_all"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString "))")))))
(DTypeSig true "ioReadAllBytesLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadAllBytesLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readAllBytes : Unit -> Array Int.  The rest of the host's stdin buffer, undecoded.")) (ELit (LString "  (func $mdk_read_all_bytes_io (result (ref eq))")) (ELit (LString "    (local $len i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_all"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $b (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (ELit (LString "    (local.set $len (array.len (local.get $b)))")) (ELit (LString "    (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $len)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $len)))")) (ELit (LString "      (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.get $out))"))))
(DTypeSig true "ioReadExactlyLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioReadExactlyLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readExactly : Int -> Option String.  1=Some the n bytes / 0=None (end of input")) (ELit (LString "  ;; or a short read, whose bytes the host has consumed).")) (ELit (LString "  (func $mdk_read_exactly_io (param $n i64) (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_exactly"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $C_Some (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (ELit (LString "      (else (ref.i31 (i32.const 1)))))"))))
(DTypeSig true "ioExecutablePathLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioExecutablePathLines" ((PVar "callW")) (EListLit (ELit (LString "  (func $mdk_executable_path_io (result (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (drop (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_executable_path"))) (ELit (LInt 0))))) (ELit (LString "))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString "))")))))
(DTypeSig true "ioArgsLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioArgsLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; build a $str from the i-th host arg (mdk_arg_len(i) + mdk_arg_byte(i,j)).")) (ELit (LString "  (func $mdk_arg_to_str (param $idx i32) (result (ref $str))")) (ELit (LString "    (local $n i32) (local $j i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_arg_len"))) (ELit (LInt 1))))) (ELit (LString " (local.get $idx)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (local.set $j (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $j) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $j) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_arg_byte"))) (ELit (LInt 2))))) (ELit (LString " (local.get $idx) (local.get $j)))"))) (ELit (LString "      (local.set $j (i32.add (local.get $j) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString " (local.get $buf)))"))) (ELit (LString "  ;; args : Unit -> List String.  Fold a Cons chain right-to-left ending in Nil.")) (ELit (LString "  (func $mdk_args_io (result (ref eq))")) (ELit (LString "    (local $c i32) (local $i i32) (local $acc (ref eq))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $c (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_args_count"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (local.set $acc (ref.i31 (i32.const 1)))")) (ELit (LString "    (local.set $i (i32.sub (local.get $c) (i32.const 1)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.lt_s (local.get $i) (i32.const 0)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $acc (struct.new $C_Cons (i32.const 0) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_arg_to_str"))) (ELit (LInt 1))))) (ELit (LString " (local.get $i)) (local.get $acc)))"))) (ELit (LString "      (local.set $i (i32.sub (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.get $acc))"))))
(DTypeSig true "copyFileLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "copyFileLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; copyFile : src path -> dst path -> src grant -> dst grant -> Result String Unit.")) (ELit (LString "  ;; A NUL in the destination is refused with the host's EINVAL text before the source is")) (ELit (LString "  ;; granted or read, the order every other engine takes; a NUL in the source is refused")) (ELit (LString "  ;; by the host at the read.")) (ELit (LString "  (func $mdk_copy_file_io (param $src (ref $str)) (param $dst (ref $str)) (param $gs (ref eq)) (param $gd (ref eq)) (result (ref eq))")) (ELit (LString "    (local $r (ref eq)) (local $b (ref $u8arr)) (local $i i32) (local $n i32)")) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $dst)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (ELit (LString "      (if (i32.eqz (array.get_u $u8arr (local.get $b) (local.get $i)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (then (return (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString ""))) (ELit (LString "          (array.new_fixed $u8arr 20 (i32.const 69) (i32.const 73) (i32.const 78) (i32.const 86) (i32.const 65) (i32.const 76) (i32.const 58) (i32.const 32) (i32.const 105) (i32.const 110) (i32.const 118) (i32.const 97) (i32.const 108) (i32.const 105) (i32.const 100) (i32.const 32) (i32.const 112) (i32.const 97) (i32.const 116) (i32.const 104)))))))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $r (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_file_bytes_io"))) (ELit (LInt 2))))) (ELit (LString " (local.get $src) (local.get $gs)))"))) (ELit (LString "    (if (result (ref eq)) (i32.eqz (struct.get $T_Result 0 (ref.cast (ref $T_Result) (local.get $r))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_bytes_io"))) (ELit (LInt 3))))) (ELit (LString " (local.get $dst) (ref.cast (ref $arr) (struct.get $C_Ok 1 (ref.cast (ref $C_Ok) (local.get $r)))) (local.get $gd)))"))) (ELit (LString "      (else (local.get $r))))"))))
(DTypeSig true "readFileBytesLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "readFileBytesLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; readFileBytes : $str path -> Result String (Array Int).  1=Ok bytes / 0=Err msg.")) (ELit (LString "  ;; Reuses the read byte-channel but rebuilds an $arr of i31 Int bytes (0..255).")) (ELit (LString "  (func $mdk_read_file_bytes_io (param $path (ref $str)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $st i32) (local $n i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $st (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_read_file"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (result (ref eq)) (local.get $st)")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $b (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (ELit (LString "        (local.set $n (array.len (local.get $b)))")) (ELit (LString "        (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $n)))")) (ELit (LString "        (local.set $i (i32.const 0))")) (ELit (LString "        (block $d (loop $l")) (ELit (LString "          (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (ELit (LString "          (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))")) (ELit (LString "          (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "        (struct.new $C_Ok (i32.const 0) (local.get $out)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
(DTypeSig true "osEntropyLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "osEntropyLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; osEntropyBytes : Int -> Array Int.  1=n random bytes / 0=a refusal (its text on the channel).")) (ELit (LString "  (func $mdk_os_entropy_io (param $n i64) (result (ref eq))")) (ELit (LString "    (local $len i32) (local $i i32) (local $b (ref $u8arr)) (local $out (ref $arr))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i32.eqz (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_os_entropy"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n))) (then ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_refused_panic"))) (ELit (LInt 0))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $b (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 0)))"))) (ELit (LString "    (local.set $len (array.len (local.get $b)))")) (ELit (LString "    (local.set $out (array.new $arr (ref.i31 (i32.const 0)) (local.get $len)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $len)))")) (ELit (LString "      (array.set $arr (local.get $out) (local.get $i) (ref.i31 (array.get_u $u8arr (local.get $b) (local.get $i))))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.get $out))"))))
(DTypeSig true "writeFileBytesLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "writeFileBytesLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; writeFileBytes : $str path -> $arr bytes -> Result String Unit.  1=Ok () / 0=Err msg.")) (ELit (LString "  ;; Stream each element's low eight bits to the host, then commit fs.writeFileSync.")) (ELit (LString "  (func $mdk_write_file_bytes_io (param $path (ref $str)) (param $ba (ref $arr)) (param $g (ref eq)) (result (ref eq))")) (ELit (LString "    (local $st i32) (local $n i32) (local $i i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))))) (ELit (LString " (local.get $g))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path"))) (ELit (LInt 1))))) (ELit (LString " (local.get $path))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $n (array.len (local.get $ba)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.and (i32.wrap_i64 ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (ref.as_non_null (array.get $arr (local.get $ba) (local.get $i))))) (i32.const 255)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $st (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_file_commit"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    (if (result (ref eq)) (local.get $st)")) (ELit (LString "      (then (struct.new $C_Ok (i32.const 0) (ref.i31 (i32.const 0))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (struct.new $C_Err (i32.const 1) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))))) (ELit (LString ")))))")))))
