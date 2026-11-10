(* Hand-written list recursion: build a 1000-element list and sum it, 20000 times. *)
let rec build n acc = if n = 0 then acc else build (n - 1) (n :: acc)

let rec sum_list acc xs =
  match xs with
  | [] -> acc
  | y :: rest -> sum_list (acc + y) rest

let rec loop acc k =
  if k = 0 then acc else loop (acc + sum_list 0 (build 1000 [ k ])) (k - 1)

let workload () = loop 0 20000

let () = print_endline (string_of_int (workload ()))
