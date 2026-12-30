# META
source_lines=93
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/async/cancel_token.mdk`.

import async.{Async, awaitAny, liftIO, run, yield}
import async.cancel_token.{CancelToken}
import async.scope.{Scope, scope}
import test.{expectAll, expectEqual, expectFalse, expectTrue}

test "a new token is not cancelled" =
  let prog : Async <> Bool =
    deferThen (CancelToken.new ()) (token => CancelToken.isCancelled token)
  expectFalse (run prog)

test "cancel cancels the token, and it stays cancelled" =
  let prog : Async <> (Bool, Bool, Bool) = defer
    token <- CancelToken.new ()
    _ <- CancelToken.cancel token
    a <- CancelToken.isCancelled token
    _ <- CancelToken.cancel token
    b <- CancelToken.isCancelled token
    deferPure (a, b, CancelToken.isCancelledNow token)
  expectEqual (True, True, True) (run prog)

test "cancelling a child leaves its parent and its sibling as they were" =
  let prog : Async <> (Bool, Bool, Bool) = defer
    parent <- CancelToken.new ()
    kid <- CancelToken.child parent
    sibling <- CancelToken.child parent
    _ <- CancelToken.cancel kid
    a <- CancelToken.isCancelled kid
    b <- CancelToken.isCancelled parent
    c <- CancelToken.isCancelled sibling
    deferPure (a, b, c)
  expectEqual (True, False, False) (run prog)

test "cancelling a parent cancels its child and grandchild" =
  let prog : Async <> (Bool, Bool, Bool) = defer
    parent <- CancelToken.new ()
    kid <- CancelToken.child parent
    grandchild <- CancelToken.child kid
    before <- CancelToken.isCancelled grandchild
    _ <- CancelToken.cancel parent
    a <- CancelToken.isCancelled kid
    b <- CancelToken.isCancelled grandchild
    deferPure (before, a, b)
  expectEqual (False, True, True) (run prog)

test "never is not cancelled, and cancelling it does nothing" =
  let prog : Async <> (Bool, Bool) = defer
    _ <- CancelToken.cancel CancelToken.never
    a <- CancelToken.isCancelled CancelToken.never
    kid <- CancelToken.child CancelToken.never
    b <- CancelToken.isCancelled kid
    deferPure (a, b)
  expectAll [
    expectEqual (False, False) (run prog),
    expectFalse (CancelToken.isCancelledNow CancelToken.never),
  ]

test "a child of a cancelled parent is cancelled from the start" =
  let prog : Async <> Bool = defer
    parent <- CancelToken.new ()
    _ <- CancelToken.cancel parent
    kid <- CancelToken.child parent
    CancelToken.isCancelled kid
  expectTrue (run prog)

-- Parks a task on the wait of the token `pick` makes from a new parent, and
-- notes when it wakes; after a few turns the parent is cancelled. Answers the
-- notes seen just before the cancel and at the end.
wakeOn : (CancelToken -> Async <> CancelToken) -> (List String, List String)
wakeOn pick =
  let log = Ref []
  let before = Ref []
  let prog : Async <> Unit = scope (owner => defer
    parent <- CancelToken.new ()
    token <- pick parent
    _ <- Scope.spawn
      owner
      (deferThen (awaitAny [CancelToken.wait token]) (_ => liftIO (_ =>
        log := "woke" :: !log)))
    _ <- yield
    _ <- yield
    _ <- yield
    _ <- liftIO (_ => before := !log)
    CancelToken.cancel parent)
  let _ = run prog
  (!before, !log)

test "the wait of a token wakes a parked task once the token is cancelled" =
  expectEqual ([], ["woke"]) (wakeOn (token => deferPure token))

test "the wait of a child wakes a parked task once its parent is cancelled" =
  expectEqual ([], ["woke"]) (wakeOn (parent => CancelToken.child parent))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "run" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTest false "a new token is not cancelled" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EVar "CancelToken.isCancelled") (EVar "token")))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Bool")))) (DoExpr (EApp (EVar "expectFalse") (EApp (EVar "run") (EVar "prog"))))))
(DTest false "cancel cancels the token, and it stays cancelled" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "token"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "token"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyCon "Bool") (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True") (EVar "True"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "cancelling a child leaves its parent and its sibling as they were" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "parent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "parent"))) (ELam ((PVar "kid")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "parent"))) (ELam ((PVar "sibling")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "kid"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "kid"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "parent"))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "sibling"))) (ELam ((PVar "c")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b") (EVar "c"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyCon "Bool") (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "False") (EVar "False"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "cancelling a parent cancels its child and grandchild" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "parent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "parent"))) (ELam ((PVar "kid")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "kid"))) (ELam ((PVar "grandchild")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "grandchild"))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "parent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "kid"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "grandchild"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (ETuple (EVar "before") (EVar "a") (EVar "b"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyCon "Bool") (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True") (EVar "True"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "never is not cancelled, and cancelling it does nothing" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "CancelToken.never"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "CancelToken.never"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "CancelToken.never"))) (ELam ((PVar "kid")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "kid"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "False"))) (EApp (EVar "run") (EVar "prog"))) (EApp (EVar "expectFalse") (EApp (EVar "CancelToken.isCancelledNow") (EVar "CancelToken.never"))))))))
(DTest false "a child of a cancelled parent is cancelled from the start" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "parent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "parent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "parent"))) (ELam ((PVar "kid")) (EApp (EVar "CancelToken.isCancelled") (EVar "kid")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Bool")))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "wakeOn" (TyFun (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "CancelToken"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wakeOn" ((PVar "pick")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "before") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "parent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "pick") (EVar "parent"))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "CancelToken.wait") (EVar "token"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (ELit (LString "woke")) (EUnOp "!" (EVar "log")))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "before")) (EUnOp "!" (EVar "log")))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "parent")))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (ETuple (EUnOp "!" (EVar "before")) (EUnOp "!" (EVar "log"))))))
(DTest false "the wait of a token wakes a parked task once the token is cancelled" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ELit (LString "woke"))))) (EApp (EVar "wakeOn") (ELam ((PVar "token")) (EApp (EVar "deferPure") (EVar "token"))))))
(DTest false "the wait of a child wakes a parked task once its parent is cancelled" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ELit (LString "woke"))))) (EApp (EVar "wakeOn") (ELam ((PVar "parent")) (EApp (EVar "CancelToken.child") (EVar "parent"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "run" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTest false "a new token is not cancelled" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EVar "CancelToken.isCancelled") (EVar "token")))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Bool")))) (DoExpr (EApp (EVar "expectFalse") (EApp (EVar "run") (EVar "prog"))))))
(DTest false "cancel cancels the token, and it stays cancelled" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "token"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "token"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyCon "Bool") (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True") (EVar "True"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "cancelling a child leaves its parent and its sibling as they were" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "parent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "parent"))) (ELam ((PVar "kid")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "parent"))) (ELam ((PVar "sibling")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "kid"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "kid"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "parent"))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "sibling"))) (ELam ((PVar "c")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b") (EVar "c"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyCon "Bool") (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "False") (EVar "False"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "cancelling a parent cancels its child and grandchild" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "parent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "parent"))) (ELam ((PVar "kid")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "kid"))) (ELam ((PVar "grandchild")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "grandchild"))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "parent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "kid"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "grandchild"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (ETuple (EVar "before") (EVar "a") (EVar "b"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyCon "Bool") (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True") (EVar "True"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "never is not cancelled, and cancelling it does nothing" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "CancelToken.never"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "CancelToken.never"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "CancelToken.never"))) (ELam ((PVar "kid")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "kid"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "False"))) (EApp (EVar "run") (EVar "prog"))) (EApp (EVar "expectFalse") (EApp (EVar "CancelToken.isCancelledNow") (EVar "CancelToken.never"))))))))
(DTest false "a child of a cancelled parent is cancelled from the start" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "parent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "parent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "parent"))) (ELam ((PVar "kid")) (EApp (EVar "CancelToken.isCancelled") (EVar "kid")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Bool")))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "wakeOn" (TyFun (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "CancelToken"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wakeOn" ((PVar "pick")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "before") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "parent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "pick") (EVar "parent"))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "CancelToken.wait") (EVar "token"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (ELit (LString "woke")) (EUnOp "!" (EVar "log")))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "before")) (EUnOp "!" (EVar "log")))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "parent")))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (ETuple (EUnOp "!" (EVar "before")) (EUnOp "!" (EVar "log"))))))
(DTest false "the wait of a token wakes a parked task once the token is cancelled" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ELit (LString "woke"))))) (EApp (EVar "wakeOn") (ELam ((PVar "token")) (EApp (EMethodRef "deferPure") (EVar "token"))))))
(DTest false "the wait of a child wakes a parked task once its parent is cancelled" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ELit (LString "woke"))))) (EApp (EVar "wakeOn") (ELam ((PVar "parent")) (EApp (EVar "CancelToken.child") (EVar "parent"))))))
