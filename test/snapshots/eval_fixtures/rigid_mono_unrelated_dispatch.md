# META
source_lines=33
stages=CORE_IR
# SOURCE
-- Dispatch on two types that share an interface, on the untyped engines: each
-- method answers by its argument's constructor, inside a constrained function and
-- in an arithmetic use.
--
-- Expected value derived by hand BEFORE running anything (AGENTS.md: a captured
-- golden records what the engine did, not what is correct):
--   tag (Bead 4)   -> "bead"    · size (Bead 4)   -> 4
--   tag (Strand 3) -> "strand"  · size (Strand 3) -> 3 * 10 = 30
--   both (Bead 4)  -> "bead" ++ "/" ++ "4"  -> "bead/4"
--   total          -> 4 + 30 = 34
--   the tuple      -> (bead, 34, bead/4, strand/30)

interface Bit a where
  tag : a -> String
  size : a -> Int

data Bead = Bead Int

data Strand = Strand Int

impl Bit Bead where
  tag _ = "bead"
  size (Bead n) = n

impl Bit Strand where
  tag _ = "strand"
  size (Strand n) = n * 10

both b = tag b ++ "/" ++ intToString (size b)

total = size (Bead 4) + size (Strand 3)

main = (tag (Bead 4), total, both (Bead 4), both (Strand 3))
# CORE_IR
(CProgram ((CBind "both" (CClause ((PVar "b")) (CBinPrim "++" (CBinPrim "++" (CApp (CVar "tag" AGlobal) ((CVar "b" (ALocal 0 0))) CallDynamic false) (CLit (LString "/"))) (CApp (CVar "intToString" AGlobal) ((CApp (CVar "size" AGlobal) ((CVar "b" (ALocal 0 0))) CallDynamic false)) CallDynamic false))))
(CBind "total" (CClause () (CBinPrim "+" (CApp (CVar "size" AGlobal) ((CApp (CVar "Bead" AGlobal) ((CLit (LInt 4))) CallExact false)) CallDynamic false) (CApp (CVar "size" AGlobal) ((CApp (CVar "Strand" AGlobal) ((CLit (LInt 3))) CallExact false)) CallDynamic false))))
(CBind "main" (CClause () (CTuple (CApp (CVar "tag" AGlobal) ((CApp (CVar "Bead" AGlobal) ((CLit (LInt 4))) CallExact false)) CallDynamic false) (CVar "total" AGlobal) (CApp (CVar "both" AGlobal) ((CApp (CVar "Bead" AGlobal) ((CLit (LInt 4))) CallExact false)) CallExact false) (CApp (CVar "both" AGlobal) ((CApp (CVar "Strand" AGlobal) ((CLit (LInt 3))) CallExact false)) CallExact false))))) ((ca "Bead" 1) (ca "Strand" 1)) ((ct "Bead" "Bead") (ct "Strand" "Strand")) ((CImplEntry "tag" 0 1 (CImplTagged "Bead" "Bit|Bead|" "Bit" ("Bead" "" "") (0) (PWild) (CLit (LString "bead")))) (CImplEntry "size" 0 1 (CImplTagged "Bead" "Bit|Bead|" "Bit" ("Bead" "" "") (0) ((PCon "Bead" (PVar "n"))) (CVar "n" (ALocal 0 0)))) (CImplEntry "tag" 0 1 (CImplTagged "Strand" "Bit|Strand|" "Bit" ("Strand" "" "") (0) (PWild) (CLit (LString "strand")))) (CImplEntry "size" 0 1 (CImplTagged "Strand" "Bit|Strand|" "Bit" ("Strand" "" "") (0) ((PCon "Strand" (PVar "n"))) (CBinPrim "*" (CVar "n" (ALocal 0 0)) (CLit (LInt 10)))))) () (facts () () () none (externs) (manifests) (origins ((function "both" (single "both")) (function "main" (single "main")) (function "total" (single "total"))) ((owner "Bead" ((constructor "Bead" (single "Bead")))) (owner "Strand" ((constructor "Strand" (single "Strand"))))))) (binder-types
(b 0 "" "b" RTValue)
(b 1 "" "n" RTValue)
(b 2 "" "n" RTValue)
(b 3 "" "both" RTValue RTValue)
(b 4 "" "total" RTValue RTValue)
(b 5 "" "main" RTValue RTValue)))
