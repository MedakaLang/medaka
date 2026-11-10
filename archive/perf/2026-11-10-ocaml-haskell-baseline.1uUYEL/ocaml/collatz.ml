(* Tail-recursive integer loops with division and remainder; no heap allocation. *)
let rec steps n acc =
  if n = 1 then acc
  else if n mod 2 = 0 then steps (n / 2) (acc + 1)
  else steps (3 * n + 1) (acc + 1)

let rec loop i acc = if i = 0 then acc else loop (i - 1) (acc + steps i 0)

let workload () = loop 1000000 0

let () = print_endline (string_of_int (workload ()))
