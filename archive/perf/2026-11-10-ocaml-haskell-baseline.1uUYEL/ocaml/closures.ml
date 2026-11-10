(* A fresh closure capturing a loop variable, applied through a higher-order function. *)
let apply f x = f x

let compose f g x = f (g x)

let rec go n acc =
  if n = 0 then acc
  else go (n - 1) (apply (compose (fun y -> y + n) (fun y -> y mod 1000003)) acc)

let workload () = go 30000000 0

let () = print_endline (string_of_int (workload ()))
