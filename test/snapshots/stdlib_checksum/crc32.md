# META
source_lines=40
stages=DESUGAR,MARK
# SOURCE
{- | The CRC-32 checksum of a byte string, the checksum of gzip, zip and PNG.

   A CRC-32 catches accidental corruption, such as flipped bits or a
   truncated file. It is not a cryptographic hash: anyone can make two
   inputs with the same checksum, so it never shows that data was not
   tampered with. `crypto.sha256` is the hash for that.

   This is the IEEE 802.3 polynomial, the one Ethernet, gzip, zip and PNG
   use. `checksum.crc32c` is the Castagnoli variant.

   The running value is the finished checksum, so a stream is summed piece
   by piece with `update`, starting from `0`. `u32.toHex` writes a checksum
   as 8 hexadecimal digits, and `u32.toBytesBE` and `u32.toBytesLE` write it
   as 4 bytes. -}

import bytes.{Bytes, encodeUtf8}
import checksum.crc_table as CrcTable

-- The reflected IEEE 802.3 polynomial, hexadecimal edb88320.
ieeeTable : CrcTable.CrcTable
ieeeTable = CrcTable.fromPolynomial 3988292384

{- | The CRC-32 of the bytes.

   > digest (encodeUtf8 "123456789")
   3421780262 -}
export
digest : Bytes -> U32
digest bs = update bs 0

{- | The checksum of the bytes already summed into `crc`, followed by `bs`.

   Start from `0`. Summing a stream piece by piece gives the same result as
   `digest` of the whole.

   > 0 |> update (encodeUtf8 "12345") |> update (encodeUtf8 "6789")
   3421780262 -}
export
update : Bytes -> U32 -> U32
update bs crc = CrcTable.update ieeeTable bs crc
# DESUGAR
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false))))
(DUse false (UseAlias ("checksum" "crc_table") "CrcTable"))
(DTypeSig false "ieeeTable" (TyCon "CrcTable.CrcTable"))
(DFunDef false "ieeeTable" () (EApp (EVar "CrcTable.fromPolynomial") (ELit (LInt 3988292384))))
(DTypeSig true "digest" (TyFun (TyCon "Bytes") (TyCon "U32")))
(DFunDef false "digest" ((PVar "bs")) (EApp (EApp (EVar "update") (EVar "bs")) (ELit (LInt 0))))
(DTypeSig true "update" (TyFun (TyCon "Bytes") (TyFun (TyCon "U32") (TyCon "U32"))))
(DFunDef false "update" ((PVar "bs") (PVar "crc")) (EApp (EApp (EApp (EVar "CrcTable.update") (EVar "ieeeTable")) (EVar "bs")) (EVar "crc")))
# MARK
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false))))
(DUse false (UseAlias ("checksum" "crc_table") "CrcTable"))
(DTypeSig false "ieeeTable" (TyCon "CrcTable.CrcTable"))
(DFunDef false "ieeeTable" () (EApp (EVar "CrcTable.fromPolynomial") (ELit (LInt 3988292384))))
(DTypeSig true "digest" (TyFun (TyCon "Bytes") (TyCon "U32")))
(DFunDef false "digest" ((PVar "bs")) (EApp (EApp (EVar "update") (EVar "bs")) (ELit (LInt 0))))
(DTypeSig true "update" (TyFun (TyCon "Bytes") (TyFun (TyCon "U32") (TyCon "U32"))))
(DFunDef false "update" ((PVar "bs") (PVar "crc")) (EApp (EApp (EApp (EVar "CrcTable.update") (EVar "ieeeTable")) (EVar "bs")) (EVar "crc")))
