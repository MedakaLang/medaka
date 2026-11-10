(* Short-lived ADT allocation: build and walk many full binary trees. *)
type tree = Leaf | Node of tree * tree

let rec make d =
  if d = 0 then Node (Leaf, Leaf) else Node (make (d - 1), make (d - 1))

let rec check t =
  match t with
  | Leaf -> 0
  | Node (l, r) -> 1 + check l + check r

let rec loop d n acc =
  if n = 0 then acc else loop d (n - 1) (acc + check (make d))

let workload () = loop 16 100 0

let () = print_endline (string_of_int (workload ()))
