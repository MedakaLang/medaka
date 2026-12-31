# META
source_lines=90
stages=DESUGAR,MARK
# SOURCE
{- | The library the package tests build and link against: two prelude-free
   modules, elaborated the way `package_main` hands a package its modules.
   Imported by the `package_build` and `vm_run` test siblings, so a change to
   the graph moves both. -}
import frontend.parser.{parse}
import frontend.desugar.{desugar, desugarIn}
import frontend.ast.{Decl}
import frontend.resolve.{openWalk, resolveGraph}
import types.tc_types.{Driven(..)}
import types.program_facts.{ProgramFacts, factsOfElabSources, factsWithEvidence}
import types.typecheck.{
  checkedFfiExternTypeNamesModules, driveInputsFor, elaborateModulesWithReport
}
import test_process.{underRoot}

-- `a` has a type with an interface and an instance of it, and a function
-- nothing references; `b` imports `a` and holds a value, so it has an
-- initialiser.
export
libraryModules : List (String, String)
libraryModules = [
  (
    "a",
    """
  public export data Box = Box Int

  export
  interface Sized t where
    size : t -> Int

  export
  impl Sized Box where
    size (Box n) = n

  export
  used : Int -> Int
  used x = x

  export
  unused : Int -> Int
  unused x = x

  export
  unbox : Box -> Int
  unbox (Box n) = n

  export
  measure : Sized t => t -> Int
  measure x = size x
  """,
  ),
  (
    "b",
    """
  import a.{used}

  export
  twice : Int -> Int
  twice x = used x

  export
  seed : Int
  seed = 7
  """,
  ),
]

-- The runtime, the facts and the elaborated modules of the library [sources],
-- prelude-free.
export
elaborateLibraries : List (String, String) ->
  <IO, FileRead> Result String (List Decl, ProgramFacts, List (String, List Decl))
elaborateLibraries sources = do
  rsrc <- readFile (underRoot "stdlib/runtime.mdk")
  let runtime = desugar (parse rsrc)
  let Driven { made = elab, outputs, ... } =
    elaborateModulesWithReport
      (driveInputsFor None False [])
      False
      None
      (resolveGraph
        (openWalk runtime [])
        (map ((m, src) => (m, desugarIn m (parse src))) sources))
  let facts =
    factsOfElabSources
      checkedFfiExternTypeNamesModules
      outputs
      elab
      elab.erEvidence
  Ok (runtime, factsWithEvidence elab.erEvidence facts, elab.erModules)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false) (mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "openWalk" false) (mem "resolveGraph" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "Driven" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false) (mem "factsOfElabSources" false) (mem "factsWithEvidence" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkedFfiExternTypeNamesModules" false) (mem "driveInputsFor" false) (mem "elaborateModulesWithReport" false))))
(DUse false (UseGroup ("test_process") ((mem "underRoot" false))))
(DTypeSig true "libraryModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "libraryModules" () (EListLit (ETuple (ELit (LString "a")) (ELit (LString "public export data Box = Box Int\n\nexport\ninterface Sized t where\n  size : t -> Int\n\nexport\nimpl Sized Box where\n  size (Box n) = n\n\nexport\nused : Int -> Int\nused x = x\n\nexport\nunused : Int -> Int\nunused x = x\n\nexport\nunbox : Box -> Int\nunbox (Box n) = n\n\nexport\nmeasure : Sized t => t -> Int\nmeasure x = size x\n"))) (ETuple (ELit (LString "b")) (ELit (LString "import a.{used}\n\nexport\ntwice : Int -> Int\ntwice x = used x\n\nexport\nseed : Int\nseed = 7\n")))))
(DTypeSig true "elaborateLibraries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "elaborateLibraries" ((PVar "sources")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EApp (EVar "underRoot") (ELit (LString "stdlib/runtime.mdk"))))) (ELam ((PVar "rsrc")) (ELet false (PVar "runtime") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "rsrc"))) (ELet false (PRec "Driven" ((rf "made" (PVar "elab")) (rf "outputs" None)) true) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EApp (EApp (EApp (EVar "driveInputsFor") (EVar "None")) (EVar "False")) (EListLit))) (EVar "False")) (EVar "None")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EVar "runtime")) (EListLit))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "src"))) (ETuple (EVar "m") (EApp (EApp (EVar "desugarIn") (EVar "m")) (EApp (EVar "parse") (EVar "src")))))) (EVar "sources")))) (ELet false (PVar "facts") (EApp (EApp (EApp (EApp (EVar "factsOfElabSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "elab")) (EFieldAccess (EVar "elab") "erEvidence")) (EApp (EVar "Ok") (ETuple (EVar "runtime") (EApp (EApp (EVar "factsWithEvidence") (EFieldAccess (EVar "elab") "erEvidence")) (EVar "facts")) (EFieldAccess (EVar "elab") "erModules")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false) (mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "openWalk" false) (mem "resolveGraph" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "Driven" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false) (mem "factsOfElabSources" false) (mem "factsWithEvidence" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkedFfiExternTypeNamesModules" false) (mem "driveInputsFor" false) (mem "elaborateModulesWithReport" false))))
(DUse false (UseGroup ("test_process") ((mem "underRoot" false))))
(DTypeSig true "libraryModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "libraryModules" () (EListLit (ETuple (ELit (LString "a")) (ELit (LString "public export data Box = Box Int\n\nexport\ninterface Sized t where\n  size : t -> Int\n\nexport\nimpl Sized Box where\n  size (Box n) = n\n\nexport\nused : Int -> Int\nused x = x\n\nexport\nunused : Int -> Int\nunused x = x\n\nexport\nunbox : Box -> Int\nunbox (Box n) = n\n\nexport\nmeasure : Sized t => t -> Int\nmeasure x = size x\n"))) (ETuple (ELit (LString "b")) (ELit (LString "import a.{used}\n\nexport\ntwice : Int -> Int\ntwice x = used x\n\nexport\nseed : Int\nseed = 7\n")))))
(DTypeSig true "elaborateLibraries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "elaborateLibraries" ((PVar "sources")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EApp (EVar "underRoot") (ELit (LString "stdlib/runtime.mdk"))))) (ELam ((PVar "rsrc")) (ELet false (PVar "runtime") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "rsrc"))) (ELet false (PRec "Driven" ((rf "made" (PVar "elab")) (rf "outputs" None)) true) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EApp (EApp (EApp (EVar "driveInputsFor") (EVar "None")) (EVar "False")) (EListLit))) (EVar "False")) (EVar "None")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EVar "runtime")) (EListLit))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "src"))) (ETuple (EVar "m") (EApp (EApp (EVar "desugarIn") (EVar "m")) (EApp (EVar "parse") (EVar "src")))))) (EVar "sources")))) (ELet false (PVar "facts") (EApp (EApp (EApp (EApp (EVar "factsOfElabSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "elab")) (EFieldAccess (EVar "elab") "erEvidence")) (EApp (EVar "Ok") (ETuple (EVar "runtime") (EApp (EApp (EVar "factsWithEvidence") (EFieldAccess (EVar "elab") "erEvidence")) (EVar "facts")) (EFieldAccess (EVar "elab") "erModules")))))))))
