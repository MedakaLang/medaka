# META
source_lines=71
stages=DESUGAR,MARK
# SOURCE
-- The package graph of a load judged from its entry as typed: the graph, or the
-- faults of its packages as the load reports them.

import support.path.{dirOf}
import driver.package_graph.{
  PackageGraph, GraphReading, entryDirOfRoots, judgePackageGraphBy
}
import list.{last}

import driver.entry_file.{entryDirectory, entryFileFrom}
import driver.load_error.{LoadError(..)}
import driver.package_faults.{packageNotes, withNotKeys}
import driver.search_roots.{findProjectRoot}

-- The faults of the packages of the load of [entry] over [roots], as that load
-- reports them, or `None` when they are valid.  A load whose entry is a copy
-- outside its project asks this of the project's own entry, so the verdict and
-- the manifests it names are the project's.
export
packageFaultsOf : String -> List String -> <IO> Option LoadError
packageFaultsOf typed roots = match packageGraphOfTyped roots typed
  Ok _ => None
  Err e => Some e

-- The entry file `entryFileOf` names for [typed] and the package graph of the
-- load of that file over [roots], or the faults that fail the load.
export
packageGraphOfTyped : List String ->
  String ->
  <IO> Result LoadError (String, PackageGraph)
packageGraphOfTyped roots typed = (judgeGraphOfTyped roots typed).gjResult

-- What the judgement of a load's package graph made: what it read, and its
-- verdict as the load reports it.
public export data GraphJudged = GraphJudged {
  gjReading : GraphReading,
  gjResult : Result LoadError (String, PackageGraph),
}

-- `packageGraphOfTyped` beside what the judgement read, on either outcome.  The
-- package of an entry with no directory is the stdlib root, which holds no
-- manifest.
export
judgeGraphOfTyped : List String -> String -> <IO> GraphJudged
judgeGraphOfTyped roots typed = match entryDirectory typed
  Some _ =>
    judgeGraphFrom (entryDirOfRoots roots typed) findProjectRoot roots typed
  None => judgeGraphFrom (dirOf typed) (_ => last roots) roots typed

-- `judgeGraphOfTyped` for the directory [home] the package of [typed] is found
-- from, finding a project root with [findRoot].
export
judgeGraphFrom : String ->
  (String -> <IO> Option String) ->
  List String ->
  String ->
  <IO> GraphJudged
judgeGraphFrom home findRoot roots typed =
  let entry = entryFileFrom home roots typed
  let (reading, verdict) = judgePackageGraphBy findRoot entry roots
  GraphJudged {
    gjReading = reading,
    gjResult = match verdict
      Err errs =>
        let rootDir = optionOrElse (_ => dirOf entry) (findRoot (dirOf entry))
        Err
          (LoadPackages
            errs
            (withNotKeys (last roots) rootDir errs (packageNotes entry errs)))
      Ok graph => Ok (entry, graph),
  }
# DESUGAR
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "GraphReading" false) (mem "entryDirOfRoots" false) (mem "judgePackageGraphBy" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "entryDirectory" false) (mem "entryFileFrom" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "package_faults") ((mem "packageNotes" false) (mem "withNotKeys" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DTypeSig true "packageFaultsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError"))))))
(DFunDef false "packageFaultsOf" ((PVar "typed") (PVar "roots")) (EMatch (EApp (EApp (EVar "packageGraphOfTyped") (EVar "roots")) (EVar "typed")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EVar "e")))))
(DTypeSig true "packageGraphOfTyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyCon "String") (TyCon "PackageGraph")))))))
(DFunDef false "packageGraphOfTyped" ((PVar "roots") (PVar "typed")) (EFieldAccess (EApp (EApp (EVar "judgeGraphOfTyped") (EVar "roots")) (EVar "typed")) "gjResult"))
(DData Public "GraphJudged" () ((variant "GraphJudged" (ConNamed (field "gjReading" (TyCon "GraphReading")) (field "gjResult" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyCon "String") (TyCon "PackageGraph"))))))) ())
(DTypeSig true "judgeGraphOfTyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "GraphJudged")))))
(DFunDef false "judgeGraphOfTyped" ((PVar "roots") (PVar "typed")) (EMatch (EApp (EVar "entryDirectory") (EVar "typed")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "typed"))) (EVar "findProjectRoot")) (EVar "roots")) (EVar "typed"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EApp (EVar "dirOf") (EVar "typed"))) (ELam (PWild) (EApp (EVar "last") (EVar "roots")))) (EVar "roots")) (EVar "typed")))))
(DTypeSig true "judgeGraphFrom" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "GraphJudged")))))))
(DFunDef false "judgeGraphFrom" ((PVar "home") (PVar "findRoot") (PVar "roots") (PVar "typed")) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "entryFileFrom") (EVar "home")) (EVar "roots")) (EVar "typed"))) (DoLet false false (PTuple (PVar "reading") (PVar "verdict")) (EApp (EApp (EApp (EVar "judgePackageGraphBy") (EVar "findRoot")) (EVar "entry")) (EVar "roots"))) (DoExpr (ERecordCreate "GraphJudged" ((fa "gjReading" (EVar "reading")) (fa "gjResult" (EMatch (EVar "verdict") (arm (PCon "Err" (PVar "errs")) () (EBlock (DoLet false false (PVar "rootDir") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "dirOf") (EVar "entry")))) (EApp (EVar "findRoot") (EApp (EVar "dirOf") (EVar "entry"))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EApp (EApp (EApp (EApp (EVar "withNotKeys") (EApp (EVar "last") (EVar "roots"))) (EVar "rootDir")) (EVar "errs")) (EApp (EApp (EVar "packageNotes") (EVar "entry")) (EVar "errs")))))))) (arm (PCon "Ok" (PVar "graph")) () (EApp (EVar "Ok") (ETuple (EVar "entry") (EVar "graph")))))))))))
# MARK
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "GraphReading" false) (mem "entryDirOfRoots" false) (mem "judgePackageGraphBy" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "entryDirectory" false) (mem "entryFileFrom" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "package_faults") ((mem "packageNotes" false) (mem "withNotKeys" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DTypeSig true "packageFaultsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError"))))))
(DFunDef false "packageFaultsOf" ((PVar "typed") (PVar "roots")) (EMatch (EApp (EApp (EVar "packageGraphOfTyped") (EVar "roots")) (EVar "typed")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EVar "e")))))
(DTypeSig true "packageGraphOfTyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyCon "String") (TyCon "PackageGraph")))))))
(DFunDef false "packageGraphOfTyped" ((PVar "roots") (PVar "typed")) (EFieldAccess (EApp (EApp (EVar "judgeGraphOfTyped") (EVar "roots")) (EVar "typed")) "gjResult"))
(DData Public "GraphJudged" () ((variant "GraphJudged" (ConNamed (field "gjReading" (TyCon "GraphReading")) (field "gjResult" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyCon "String") (TyCon "PackageGraph"))))))) ())
(DTypeSig true "judgeGraphOfTyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "GraphJudged")))))
(DFunDef false "judgeGraphOfTyped" ((PVar "roots") (PVar "typed")) (EMatch (EApp (EVar "entryDirectory") (EVar "typed")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "typed"))) (EVar "findProjectRoot")) (EVar "roots")) (EVar "typed"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EApp (EVar "dirOf") (EVar "typed"))) (ELam (PWild) (EApp (EVar "last") (EVar "roots")))) (EVar "roots")) (EVar "typed")))))
(DTypeSig true "judgeGraphFrom" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "GraphJudged")))))))
(DFunDef false "judgeGraphFrom" ((PVar "home") (PVar "findRoot") (PVar "roots") (PVar "typed")) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "entryFileFrom") (EVar "home")) (EVar "roots")) (EVar "typed"))) (DoLet false false (PTuple (PVar "reading") (PVar "verdict")) (EApp (EApp (EApp (EVar "judgePackageGraphBy") (EVar "findRoot")) (EVar "entry")) (EVar "roots"))) (DoExpr (ERecordCreate "GraphJudged" ((fa "gjReading" (EVar "reading")) (fa "gjResult" (EMatch (EVar "verdict") (arm (PCon "Err" (PVar "errs")) () (EBlock (DoLet false false (PVar "rootDir") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "dirOf") (EVar "entry")))) (EApp (EVar "findRoot") (EApp (EVar "dirOf") (EVar "entry"))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EApp (EApp (EApp (EApp (EVar "withNotKeys") (EApp (EVar "last") (EVar "roots"))) (EVar "rootDir")) (EVar "errs")) (EApp (EApp (EVar "packageNotes") (EVar "entry")) (EVar "errs")))))))) (arm (PCon "Ok" (PVar "graph")) () (EApp (EVar "Ok") (ETuple (EVar "entry") (EVar "graph")))))))))))
