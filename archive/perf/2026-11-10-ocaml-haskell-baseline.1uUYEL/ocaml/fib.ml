(* Calls and integer arithmetic; no heap allocation. *)
let rec fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)

let workload () = fib 38

let () = print_endline (string_of_int (workload ()))
