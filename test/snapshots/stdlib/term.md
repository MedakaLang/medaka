# META
source_lines=152
stages=DESUGAR,MARK
# SOURCE
{- | Whether input and output are connected to a terminal, how big the terminal
   is, and whether to use color.

   A terminal is a text screen with a person in front of it. A program's
   standard input, output or error may instead be a file or a pipe to another
   program, where the escapes that color text are only noise. `connected`
   tells the two apart, `size` gives the terminal's width and height, and
   `colorEnabled` gives the usual default for color, which a user can override
   with environment variables.

   The module `term.style` makes the colored text. `term.style.paint` takes a
   `Bool` that turns color off, so a program asks once and passes the answer
   on:

   ```medaka
   import term as Term
   import term.style.{Color(..), bold, color, paint}

   main =
     let on = Term.colorEnabled Term.stderr
     ePutStrLn "\{paint on (bold ++ color Red) "error"}: no such file"
   ```

   Asking about a stream has the effect of using that stream, so a program
   that already writes to `stderr` may ask about it. Ask about the stream the
   text goes to: `stdout` is often a pipe while `stderr` is a terminal. -}

-- # Streams

{- | One of the program's three standard streams.

   The parameter is the effect of using the stream, which is also the effect
   of asking about it. The only values are `stdin`, `stdout` and `stderr`. -}
export data Stream (e : Effect) = Stream Int

{- | Standard input. -}
export
stdin : Stream <Stdin>
stdin = Stream 0

{- | Standard output. -}
export
stdout : Stream <Stdout>
stdout = Stream 1

{- | Standard error. -}
export
stderr : Stream <Stderr>
stderr = Stream 2

-- # Terminals

{- | Whether the stream is connected to a terminal, rather than to a file, a
   pipe or nothing.

   A program compiled to WebAssembly hands its output to its host and has no
   terminal, so there the answer is always `False`.

   ```medaka
   import term

   main =
     if Term.connected Term.stdin then println "type a name, then Enter"
     println "hello, \{readLine ()}"
   ``` -}
export
connected : Stream e -> <e> Bool
connected (Stream fd) = isTerminalFd fd

{- | The visible area of a terminal, in character cells. -}
public export data Size = Size {
  width : Int,
  height : Int,
} deriving (Eq, Debug)

{- | The size of the terminal the stream is connected to.

   It is `None` when the stream is not connected to a terminal, and when the
   terminal does not know its size. The user can resize a terminal while the
   program runs, so each call asks again.

   ```medaka
   import list.{replicate}
   import term

   main =
     let columns = optionOr 80 (map (s => s.width) (Term.size Term.stdout))
     println (stringConcat (replicate columns "-"))
   ``` -}
export
size : Stream e -> <e> Option Size
size (Stream fd) = sizeOf (terminalWidthFd fd) (terminalHeightFd fd)

-- The system reports a dimension it does not know as 0.
sizeOf : Int -> Int -> Option Size
sizeOf width height
  | width > 0 && height > 0 = Some Size { width = width, height = height }
  | otherwise = None

-- # Color

{- | Whether to color text written to the stream, by the usual conventions.

   The first of these that applies decides:

   1. `NO_COLOR` is set to anything but the empty text: no color.
   2. `FORCE_COLOR` is set to anything but the empty text, "0" or "false":
      color, even when the stream is a file or a pipe.
   3. `TERM` is "dumb", for a terminal that cannot show color: no color.
   4. Otherwise, color when the stream is `connected` to a terminal.

   A program with an option of its own for color uses that in place of this
   answer when the option is given.

   ```medaka
   import term
   import term.style.{Color(..), color, paint}

   main =
     let on = Term.colorEnabled Term.stdout
     println (paint on (color Green) "passed")
   ``` -}
export
colorEnabled : Stream e ->
  <Env "NO_COLOR", Env "FORCE_COLOR", Env "TERM" | e> Bool
colorEnabled stream =
  let settings = Settings {
    noColor = getEnv "NO_COLOR",
    forceColor = getEnv "FORCE_COLOR",
    terminalType = getEnv "TERM",
  }
  colorDefault settings (connected stream)

-- The values of `NO_COLOR`, `FORCE_COLOR` and `TERM`, `None` for one that is
-- unset.
data Settings = Settings {
  noColor : Option String,
  forceColor : Option String,
  terminalType : Option String,
}

-- The answer of `colorEnabled` for these variables and a stream that is or is
-- not connected to a terminal.
colorDefault : Settings -> Bool -> Bool
colorDefault settings onTerminal
  | settingIsNot [""] settings.noColor = False
  | settingIsNot ["", "0", "false"] settings.forceColor = True
  | otherwise = onTerminal && settings.terminalType /= Some "dumb"

-- Whether a variable is set to a value outside the list.
settingIsNot : List String -> Option String -> Bool
settingIsNot ignored setting = any (value => not (elem value ignored)) setting
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DData Abstract "Stream" ("e") ((variant "Stream" (ConPos (TyCon "Int")))) ())
(DTypeSig true "stdin" (TyApp (TyCon "Stream") (TyRow ("Stdin") None)))
(DFunDef false "stdin" () (EApp (EVar "Stream") (ELit (LInt 0))))
(DTypeSig true "stdout" (TyApp (TyCon "Stream") (TyRow ("Stdout") None)))
(DFunDef false "stdout" () (EApp (EVar "Stream") (ELit (LInt 1))))
(DTypeSig true "stderr" (TyApp (TyCon "Stream") (TyRow ("Stderr") None)))
(DFunDef false "stderr" () (EApp (EVar "Stream") (ELit (LInt 2))))
(DTypeSig true "connected" (TyFun (TyApp (TyCon "Stream") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Bool"))))
(DFunDef false "connected" ((PCon "Stream" (PVar "fd"))) (EApp (EVar "isTerminalFd") (EVar "fd")))
(DData Public "Size" () ((variant "Size" (ConNamed (field "width" (TyCon "Int")) (field "height" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Size")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Size" ((rf "width" (PVar "$der$a0")) (rf "height" (PVar "$der$a1"))) false) (PRec "Size" ((rf "width" (PVar "$der$b0")) (rf "height" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Size")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Size" ((rf "width" (PVar "$der$a0")) (rf "height" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Size {")) (ELit (LString " width = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", height = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Stream") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Size")))))
(DFunDef false "size" ((PCon "Stream" (PVar "fd"))) (EApp (EApp (EVar "sizeOf") (EApp (EVar "terminalWidthFd") (EVar "fd"))) (EApp (EVar "terminalHeightFd") (EVar "fd"))))
(DTypeSig false "sizeOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Size")))))
(DFunDef false "sizeOf" ((PVar "width") (PVar "height")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "width") (ELit (LInt 0))) (EBinOp ">" (EVar "height") (ELit (LInt 0)))) (EApp (EVar "Some") (ERecordCreate "Size" ((fa "width" (EVar "width")) (fa "height" (EVar "height"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "colorEnabled" (TyFun (TyApp (TyCon "Stream") (TyVar "e")) (TyEffect ((atom "Env" "NO_COLOR") (atom "Env" "FORCE_COLOR") (atom "Env" "TERM")) (Some "e") (TyCon "Bool"))))
(DFunDef false "colorEnabled" ((PVar "stream")) (EBlock (DoLet false false (PVar "settings") (ERecordCreate "Settings" ((fa "noColor" (EApp (EVar "getEnv") (ELit (LString "NO_COLOR")))) (fa "forceColor" (EApp (EVar "getEnv") (ELit (LString "FORCE_COLOR")))) (fa "terminalType" (EApp (EVar "getEnv") (ELit (LString "TERM"))))))) (DoExpr (EApp (EApp (EVar "colorDefault") (EVar "settings")) (EApp (EVar "connected") (EVar "stream"))))))
(DData Private "Settings" () ((variant "Settings" (ConNamed (field "noColor" (TyApp (TyCon "Option") (TyCon "String"))) (field "forceColor" (TyApp (TyCon "Option") (TyCon "String"))) (field "terminalType" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "colorDefault" (TyFun (TyCon "Settings") (TyFun (TyCon "Bool") (TyCon "Bool"))))
(DFunDef false "colorDefault" ((PVar "settings") (PVar "onTerminal")) (EIf (EApp (EApp (EVar "settingIsNot") (EListLit (ELit (LString "")))) (EFieldAccess (EVar "settings") "noColor")) (EVar "False") (EIf (EApp (EApp (EVar "settingIsNot") (EListLit (ELit (LString "")) (ELit (LString "0")) (ELit (LString "false")))) (EFieldAccess (EVar "settings") "forceColor")) (EVar "True") (EIf (EVar "otherwise") (EBinOp "&&" (EVar "onTerminal") (EBinOp "/=" (EFieldAccess (EVar "settings") "terminalType") (EApp (EVar "Some") (ELit (LString "dumb"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "settingIsNot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "settingIsNot" ((PVar "ignored") (PVar "setting")) (EApp (EApp (EVar "any") (ELam ((PVar "value")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "value")) (EVar "ignored"))))) (EVar "setting")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DData Abstract "Stream" ("e") ((variant "Stream" (ConPos (TyCon "Int")))) ())
(DTypeSig true "stdin" (TyApp (TyCon "Stream") (TyRow ("Stdin") None)))
(DFunDef false "stdin" () (EApp (EVar "Stream") (ELit (LInt 0))))
(DTypeSig true "stdout" (TyApp (TyCon "Stream") (TyRow ("Stdout") None)))
(DFunDef false "stdout" () (EApp (EVar "Stream") (ELit (LInt 1))))
(DTypeSig true "stderr" (TyApp (TyCon "Stream") (TyRow ("Stderr") None)))
(DFunDef false "stderr" () (EApp (EVar "Stream") (ELit (LInt 2))))
(DTypeSig true "connected" (TyFun (TyApp (TyCon "Stream") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Bool"))))
(DFunDef false "connected" ((PCon "Stream" (PVar "fd"))) (EApp (EVar "isTerminalFd") (EVar "fd")))
(DData Public "Size" () ((variant "Size" (ConNamed (field "width" (TyCon "Int")) (field "height" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Size")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Size" ((rf "width" (PVar "$der$a0")) (rf "height" (PVar "$der$a1"))) false) (PRec "Size" ((rf "width" (PVar "$der$b0")) (rf "height" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Size")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Size" ((rf "width" (PVar "$der$a0")) (rf "height" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Size {")) (ELit (LString " width = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", height = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Stream") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Size")))))
(DFunDef false "size" ((PCon "Stream" (PVar "fd"))) (EApp (EApp (EVar "sizeOf") (EApp (EVar "terminalWidthFd") (EVar "fd"))) (EApp (EVar "terminalHeightFd") (EVar "fd"))))
(DTypeSig false "sizeOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Size")))))
(DFunDef false "sizeOf" ((PVar "width") (PVar "height")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "width") (ELit (LInt 0))) (EBinOp ">" (EVar "height") (ELit (LInt 0)))) (EApp (EVar "Some") (ERecordCreate "Size" ((fa "width" (EVar "width")) (fa "height" (EVar "height"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "colorEnabled" (TyFun (TyApp (TyCon "Stream") (TyVar "e")) (TyEffect ((atom "Env" "NO_COLOR") (atom "Env" "FORCE_COLOR") (atom "Env" "TERM")) (Some "e") (TyCon "Bool"))))
(DFunDef false "colorEnabled" ((PVar "stream")) (EBlock (DoLet false false (PVar "settings") (ERecordCreate "Settings" ((fa "noColor" (EApp (EVar "getEnv") (ELit (LString "NO_COLOR")))) (fa "forceColor" (EApp (EVar "getEnv") (ELit (LString "FORCE_COLOR")))) (fa "terminalType" (EApp (EVar "getEnv") (ELit (LString "TERM"))))))) (DoExpr (EApp (EApp (EVar "colorDefault") (EVar "settings")) (EApp (EVar "connected") (EVar "stream"))))))
(DData Private "Settings" () ((variant "Settings" (ConNamed (field "noColor" (TyApp (TyCon "Option") (TyCon "String"))) (field "forceColor" (TyApp (TyCon "Option") (TyCon "String"))) (field "terminalType" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "colorDefault" (TyFun (TyCon "Settings") (TyFun (TyCon "Bool") (TyCon "Bool"))))
(DFunDef false "colorDefault" ((PVar "settings") (PVar "onTerminal")) (EIf (EApp (EApp (EVar "settingIsNot") (EListLit (ELit (LString "")))) (EFieldAccess (EVar "settings") "noColor")) (EVar "False") (EIf (EApp (EApp (EVar "settingIsNot") (EListLit (ELit (LString "")) (ELit (LString "0")) (ELit (LString "false")))) (EFieldAccess (EVar "settings") "forceColor")) (EVar "True") (EIf (EVar "otherwise") (EBinOp "&&" (EVar "onTerminal") (EBinOp "/=" (EFieldAccess (EVar "settings") "terminalType") (EApp (EVar "Some") (ELit (LString "dumb"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "settingIsNot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "settingIsNot" ((PVar "ignored") (PVar "setting")) (EApp (EApp (EDictApp "any") (ELam ((PVar "value")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "value")) (EVar "ignored"))))) (EVar "setting")))
