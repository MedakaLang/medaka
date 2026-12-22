# META
source_lines=42
stages=DESUGAR,MARK
# SOURCE
{- | The CRC-32C checksum of a byte string, the Castagnoli variant of CRC-32.

   CRC-32C is the checksum of iSCSI, ext4, SCTP, LevelDB and RocksDB, Snappy
   framing, and the object checksums of S3 and Cloud Storage. It catches
   accidental corruption, such as flipped bits or a truncated file. It is not
   a cryptographic hash: anyone can make two inputs with the same checksum,
   so it never shows that data was not tampered with. `crypto.sha256` is the
   hash for that.

   It differs from `checksum.crc32` only in its polynomial, so the two give
   different values for the same bytes.

   The running value is the finished checksum, so a stream is summed piece
   by piece with `update`, starting from `0`. `u32.toHex` writes a checksum
   as 8 hexadecimal digits, and `u32.toBytesBE` and `u32.toBytesLE` write it
   as 4 bytes. -}

import bytes.{Bytes, encodeUtf8}
import checksum.crc_table as CrcTable

-- The reflected Castagnoli polynomial, hexadecimal 82f63b78.
castagnoliTable : CrcTable.CrcTable
castagnoliTable = CrcTable.fromPolynomial 2197175160

{- | The CRC-32C of the bytes.

   > digest (encodeUtf8 "123456789")
   3808858755 -}
export
digest : Bytes -> U32
digest bs = update bs 0

{- | The checksum of the bytes already summed into `crc`, followed by `bs`.

   Start from `0`. Summing a stream piece by piece gives the same result as
   `digest` of the whole.

   > 0 |> update (encodeUtf8 "12345") |> update (encodeUtf8 "6789")
   3808858755 -}
export
update : Bytes -> U32 -> U32
update bs crc = CrcTable.update castagnoliTable bs crc
# DESUGAR
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false))))
(DUse false (UseAlias ("checksum" "crc_table") "CrcTable"))
(DTypeSig false "castagnoliTable" (TyCon "CrcTable.CrcTable"))
(DFunDef false "castagnoliTable" () (EApp (EVar "CrcTable.fromPolynomial") (ELit (LInt 2197175160))))
(DTypeSig true "digest" (TyFun (TyCon "Bytes") (TyCon "U32")))
(DFunDef false "digest" ((PVar "bs")) (EApp (EApp (EVar "update") (EVar "bs")) (ELit (LInt 0))))
(DTypeSig true "update" (TyFun (TyCon "Bytes") (TyFun (TyCon "U32") (TyCon "U32"))))
(DFunDef false "update" ((PVar "bs") (PVar "crc")) (EApp (EApp (EApp (EVar "CrcTable.update") (EVar "castagnoliTable")) (EVar "bs")) (EVar "crc")))
# MARK
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false))))
(DUse false (UseAlias ("checksum" "crc_table") "CrcTable"))
(DTypeSig false "castagnoliTable" (TyCon "CrcTable.CrcTable"))
(DFunDef false "castagnoliTable" () (EApp (EVar "CrcTable.fromPolynomial") (ELit (LInt 2197175160))))
(DTypeSig true "digest" (TyFun (TyCon "Bytes") (TyCon "U32")))
(DFunDef false "digest" ((PVar "bs")) (EApp (EApp (EVar "update") (EVar "bs")) (ELit (LInt 0))))
(DTypeSig true "update" (TyFun (TyCon "Bytes") (TyFun (TyCon "U32") (TyCon "U32"))))
(DFunDef false "update" ((PVar "bs") (PVar "crc")) (EApp (EApp (EApp (EVar "CrcTable.update") (EVar "castagnoliTable")) (EVar "bs")) (EVar "crc")))
