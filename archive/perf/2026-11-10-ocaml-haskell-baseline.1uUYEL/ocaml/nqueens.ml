(* Backtracking search over lists: count the solutions to 12 queens. *)
let rec safe q d qs =
  match qs with
  | [] -> true
  | x :: rest ->
      not (x = q) && not (x = q + d) && not (x = q - d) && safe q (d + 1) rest

let rec solve n k qs = if k = 0 then 1 else try_cols n k qs 1 0

and try_cols n k qs c acc =
  if c > n then acc
  else
    try_cols n k qs (c + 1)
      (if safe c 1 qs then acc + solve n (k - 1) (c :: qs) else acc)

let workload () = solve 12 12 []

let () = print_endline (string_of_int (workload ()))
