-- Compiler-shaped symbolic work: build expression trees, differentiate, simplify, evaluate.
data Expr = Num !Int | Var | Add !Expr !Expr | Mul !Expr !Expr | Neg !Expr

build :: Int -> Int -> Expr
build d s =
  if d == 0
    then if s `rem` 2 == 0 then Var else Num (s `rem` 10)
    else
      let l = build (d - 1) ((s * 7 + 1) `rem` 1009)
          r = build (d - 1) ((s * 11 + 5) `rem` 1013)
       in case s `rem` 3 of
            0 -> Add l r
            1 -> Mul l r
            _ -> Neg (Add l r)

deriv :: Expr -> Expr
deriv e = case e of
  Num _ -> Num 0
  Var -> Num 1
  Add a b -> Add (deriv a) (deriv b)
  Mul a b -> Add (Mul (deriv a) b) (Mul a (deriv b))
  Neg a -> Neg (deriv a)

simpAdd :: Expr -> Expr -> Expr
simpAdd (Num 0) b = b
simpAdd a (Num 0) = a
simpAdd (Num x) (Num y) = Num ((x + y) `rem` 1000003)
simpAdd a b = Add a b

simpMul :: Expr -> Expr -> Expr
simpMul (Num 0) _ = Num 0
simpMul _ (Num 0) = Num 0
simpMul (Num 1) b = b
simpMul a (Num 1) = a
simpMul (Num x) (Num y) = Num (x * y `rem` 1000003)
simpMul a b = Mul a b

simpNeg :: Expr -> Expr
simpNeg (Num 0) = Num 0
simpNeg (Neg a) = a
simpNeg a = Neg a

simp :: Expr -> Expr
simp e = case e of
  Add a b -> simpAdd (simp a) (simp b)
  Mul a b -> simpMul (simp a) (simp b)
  Neg a -> simpNeg (simp a)
  _ -> e

eval :: Expr -> Int -> Int
eval e x = case e of
  Num n -> n
  Var -> x
  Add a b -> (eval a x + eval b x) `rem` 1000003
  Mul a b -> eval a x * eval b x `rem` 1000003
  Neg a -> (1000003 - eval a x) `rem` 1000003

count :: Expr -> Int
count e = case e of
  Add a b -> 1 + count a + count b
  Mul a b -> 1 + count a + count b
  Neg a -> 1 + count a
  _ -> 1

loop :: Int -> Int -> Int
loop i acc =
  if i == 0
    then acc
    else
      let d = simp (deriv (build 10 i))
       in loop (i - 1) ((acc + eval d (i `rem` 17) + count d) `rem` 1000003)

workload :: () -> Int
workload _ = loop 1000 0

main :: IO ()
main = putStrLn (show (workload ()))
