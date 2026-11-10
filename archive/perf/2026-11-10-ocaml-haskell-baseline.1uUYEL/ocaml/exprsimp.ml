(* Compiler-shaped symbolic work: build expression trees, differentiate, simplify, evaluate. *)
type expr = Num of int | Var | Add of expr * expr | Mul of expr * expr | Neg of expr

let rec build d s =
  if d = 0 then (if s mod 2 = 0 then Var else Num (s mod 10))
  else
    let l = build (d - 1) ((s * 7 + 1) mod 1009) in
    let r = build (d - 1) ((s * 11 + 5) mod 1013) in
    match s mod 3 with
    | 0 -> Add (l, r)
    | 1 -> Mul (l, r)
    | _ -> Neg (Add (l, r))

let rec deriv e =
  match e with
  | Num _ -> Num 0
  | Var -> Num 1
  | Add (a, b) -> Add (deriv a, deriv b)
  | Mul (a, b) -> Add (Mul (deriv a, b), Mul (a, deriv b))
  | Neg a -> Neg (deriv a)

let simp_add a b =
  match a, b with
  | Num 0, b -> b
  | a, Num 0 -> a
  | Num x, Num y -> Num ((x + y) mod 1000003)
  | a, b -> Add (a, b)

let simp_mul a b =
  match a, b with
  | Num 0, _ -> Num 0
  | _, Num 0 -> Num 0
  | Num 1, b -> b
  | a, Num 1 -> a
  | Num x, Num y -> Num (x * y mod 1000003)
  | a, b -> Mul (a, b)

let simp_neg a =
  match a with
  | Num 0 -> Num 0
  | Neg a -> a
  | a -> Neg a

let rec simp e =
  match e with
  | Add (a, b) -> simp_add (simp a) (simp b)
  | Mul (a, b) -> simp_mul (simp a) (simp b)
  | Neg a -> simp_neg (simp a)
  | _ -> e

let rec eval e x =
  match e with
  | Num n -> n
  | Var -> x
  | Add (a, b) -> (eval a x + eval b x) mod 1000003
  | Mul (a, b) -> eval a x * eval b x mod 1000003
  | Neg a -> (1000003 - eval a x) mod 1000003

let rec count e =
  match e with
  | Add (a, b) -> 1 + count a + count b
  | Mul (a, b) -> 1 + count a + count b
  | Neg a -> 1 + count a
  | _ -> 1

let rec loop i acc =
  if i = 0 then acc
  else
    let d = simp (deriv (build 10 i)) in
    loop (i - 1) ((acc + eval d (i mod 17) + count d) mod 1000003)

let workload () = loop 1000 0

let () = print_endline (string_of_int (workload ()))
