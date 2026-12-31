# META
source_lines=122
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_data.mdk — a built reference index, and the questions asked of it.
-- `defsOf` and `usesOf` cost what they answer, and the occurrences at a place the size of
-- the one file.

import frontend.ast.{Loc}
import hash_map.{HashMap, get as hmGet, keys as hmKeys}
import list.{reverse}

--   defs     : key -> its declarations, as (uri, span), newest first and none twice
--   refs     : key -> its uses, as (uri, span), newest first
--   occ      : uri -> the uses and declarations in that file, with their keys
--   looseIn  : uri -> the uses the parse gives no position for (`LooseUse`)
--   declared : every top-level declaration site, newest first (`Declared`)
--   impls    : every `impl` and derived instance, newest first (`ImplSite`)
--   imports  : key -> the import members that name it
--   modules  : module id -> the ids it imports
--   aliases  : a type alias's key -> the key of the type at its head
--   renames  : key -> the other names `import m.{f as g}` gives it
--   spans    : uri -> the first and last line of each declaration, last first
public export data RefIndex = RefIndex {
  defs : HashMap String (Ref (List (String, Loc))),
  refs : HashMap String (Ref (List (String, Loc))),
  occ : HashMap String (Ref (List (Loc, String))),
  looseIn : HashMap String (Ref (List LooseUse)),
  declared : List Declared,
  impls : List ImplSite,
  imports : HashMap String (Ref (List (String, Loc))),
  modules : HashMap String (List String),
  aliases : HashMap String String,
  renames : HashMap String (List String),
  spans : HashMap String (Ref (List (Int, Int))),
  ops : Int,
}

-- A use whose name token the parse does not locate: a constraint head, a field
-- label.  [luName] is the name as written, without a
-- qualifier; [luFirst] and [luLast] are the 1-based lines of its declaration.  [luAt]
-- is set for a field label beside a variable of its name: the variable's token, which is
-- the label's too in the pun `{ x }` and not in `{ x = x }`.  [luBinder]
-- marks the binding site of a local, which a pattern read from an expression (a
-- lambda's parameter) does not locate.
public export data LooseUse = LooseUse {
  luKey : String,
  luName : String,
  luUri : String,
  luFirst : Int,
  luLast : Int,
  luAt : Option Loc,
  luBinder : Bool,
}

-- `FormSignature` is a value's type signature, apart from its clauses.
public export data DeclForm =
  | FormSignature
  | FormInterface
  | FormPlain
  deriving (Eq)

-- One declaration site of a top-level binder.  [dcOwner] is the type or interface
-- a constructor, field or method belongs to.  [dcExact] says [dcLoc] is the name's
-- own token rather than its declaration's name.
public export data Declared = Declared {
  dcKey : String,
  dcNs : String,
  dcName : String,
  dcModule : String,
  dcOwner : Option String,
  dcUri : String,
  dcLoc : Loc,
  dcExact : Bool,
  dcPublic : Bool,
  dcForm : DeclForm,
  dcFirst : Int,
  dcLast : Int,
}

-- One instance of an interface: an `impl`, or a type's `deriving` entry.
-- [isTypes] holds the key of each head type that names one, and [isMethods] the
-- method clause heads the `impl` writes.
public export data ImplSite = ImplSite {
  isIface : String,
  isTypes : List String,
  isUri : String,
  isLoc : Loc,
  isMethods : List (String, Loc),
  isDerived : Bool,
  isFirst : Int,
  isLast : Int,
}

-- Every definition site of a key, in the order they were recorded; none for a name the
-- project does not define.  Each clause of a function is one, and so is each clause head
-- of a method in an `impl`, after the method's declaration: a rename has to edit all.
export
defsOf : RefIndex -> String -> List (String, Loc)
defsOf idx key = match hmGet key idx.defs
  Some r => reverse !r
  None => []

-- Every use of a key, in the order they were recorded.
export
usesOf : RefIndex -> String -> List (String, Loc)
usesOf idx key = match hmGet key idx.refs
  Some r => reverse !r
  None => []

-- The probes and pushes the build made, by which its growth is graded.
export
riOps : RefIndex -> Int
riOps idx = idx.ops

-- Every key with a definition site.
export
allDefKeys : RefIndex -> List String
allDefKeys idx = hmKeys idx.defs

-- The occurrences a question about a place in [uri] goes through: that file's own.
export
occCountFor : RefIndex -> String -> Int
occCountFor idx uri = match hmGet uri idx.occ
  Some r => length !r
  None => 0
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "keys" false "hmKeys"))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "RefIndex" () ((variant "RefIndex" (ConNamed (field "defs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "refs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "occ" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "looseIn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))))) (field "declared" (TyApp (TyCon "List") (TyCon "Declared"))) (field "impls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "imports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "modules" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "renames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "spans" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (field "ops" (TyCon "Int"))))) ())
(DData Public "LooseUse" () ((variant "LooseUse" (ConNamed (field "luKey" (TyCon "String")) (field "luName" (TyCon "String")) (field "luUri" (TyCon "String")) (field "luFirst" (TyCon "Int")) (field "luLast" (TyCon "Int")) (field "luAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "luBinder" (TyCon "Bool"))))) ())
(DData Public "DeclForm" () ((variant "FormSignature" (ConPos)) (variant "FormInterface" (ConPos)) (variant "FormPlain" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DeclForm")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FormSignature") (PCon "FormSignature")) () (EVar "True")) (arm (PTuple (PCon "FormInterface") (PCon "FormInterface")) () (EVar "True")) (arm (PTuple (PCon "FormPlain") (PCon "FormPlain")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Declared" () ((variant "Declared" (ConNamed (field "dcKey" (TyCon "String")) (field "dcNs" (TyCon "String")) (field "dcName" (TyCon "String")) (field "dcModule" (TyCon "String")) (field "dcOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcUri" (TyCon "String")) (field "dcLoc" (TyCon "Loc")) (field "dcExact" (TyCon "Bool")) (field "dcPublic" (TyCon "Bool")) (field "dcForm" (TyCon "DeclForm")) (field "dcFirst" (TyCon "Int")) (field "dcLast" (TyCon "Int"))))) ())
(DData Public "ImplSite" () ((variant "ImplSite" (ConNamed (field "isIface" (TyCon "String")) (field "isTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "isUri" (TyCon "String")) (field "isLoc" (TyCon "Loc")) (field "isMethods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))) (field "isDerived" (TyCon "Bool")) (field "isFirst" (TyCon "Int")) (field "isLast" (TyCon "Int"))))) ())
(DTypeSig true "defsOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "defsOf" ((PVar "idx") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "idx") "defs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "reverse") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "usesOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "usesOf" ((PVar "idx") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "idx") "refs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "reverse") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "riOps" (TyFun (TyCon "RefIndex") (TyCon "Int")))
(DFunDef false "riOps" ((PVar "idx")) (EFieldAccess (EVar "idx") "ops"))
(DTypeSig true "allDefKeys" (TyFun (TyCon "RefIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allDefKeys" ((PVar "idx")) (EApp (EVar "hmKeys") (EFieldAccess (EVar "idx") "defs")))
(DTypeSig true "occCountFor" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "occCountFor" ((PVar "idx") (PVar "uri")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "uri")) (EFieldAccess (EVar "idx") "occ")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "length") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (ELit (LInt 0)))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "keys" false "hmKeys"))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "RefIndex" () ((variant "RefIndex" (ConNamed (field "defs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "refs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "occ" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "looseIn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))))) (field "declared" (TyApp (TyCon "List") (TyCon "Declared"))) (field "impls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "imports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "modules" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "renames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "spans" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (field "ops" (TyCon "Int"))))) ())
(DData Public "LooseUse" () ((variant "LooseUse" (ConNamed (field "luKey" (TyCon "String")) (field "luName" (TyCon "String")) (field "luUri" (TyCon "String")) (field "luFirst" (TyCon "Int")) (field "luLast" (TyCon "Int")) (field "luAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "luBinder" (TyCon "Bool"))))) ())
(DData Public "DeclForm" () ((variant "FormSignature" (ConPos)) (variant "FormInterface" (ConPos)) (variant "FormPlain" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DeclForm")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FormSignature") (PCon "FormSignature")) () (EVar "True")) (arm (PTuple (PCon "FormInterface") (PCon "FormInterface")) () (EVar "True")) (arm (PTuple (PCon "FormPlain") (PCon "FormPlain")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Declared" () ((variant "Declared" (ConNamed (field "dcKey" (TyCon "String")) (field "dcNs" (TyCon "String")) (field "dcName" (TyCon "String")) (field "dcModule" (TyCon "String")) (field "dcOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcUri" (TyCon "String")) (field "dcLoc" (TyCon "Loc")) (field "dcExact" (TyCon "Bool")) (field "dcPublic" (TyCon "Bool")) (field "dcForm" (TyCon "DeclForm")) (field "dcFirst" (TyCon "Int")) (field "dcLast" (TyCon "Int"))))) ())
(DData Public "ImplSite" () ((variant "ImplSite" (ConNamed (field "isIface" (TyCon "String")) (field "isTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "isUri" (TyCon "String")) (field "isLoc" (TyCon "Loc")) (field "isMethods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))) (field "isDerived" (TyCon "Bool")) (field "isFirst" (TyCon "Int")) (field "isLast" (TyCon "Int"))))) ())
(DTypeSig true "defsOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "defsOf" ((PVar "idx") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "idx") "defs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "reverse") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "usesOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "usesOf" ((PVar "idx") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "idx") "refs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "reverse") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "riOps" (TyFun (TyCon "RefIndex") (TyCon "Int")))
(DFunDef false "riOps" ((PVar "idx")) (EFieldAccess (EVar "idx") "ops"))
(DTypeSig true "allDefKeys" (TyFun (TyCon "RefIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allDefKeys" ((PVar "idx")) (EApp (EVar "hmKeys") (EFieldAccess (EVar "idx") "defs")))
(DTypeSig true "occCountFor" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "occCountFor" ((PVar "idx") (PVar "uri")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "uri")) (EFieldAccess (EVar "idx") "occ")) (arm (PCon "Some" (PVar "r")) () (EApp (EMethodRef "length") (EUnOp "!" (EVar "r")))) (arm (PCon "None") () (ELit (LInt 0)))))
