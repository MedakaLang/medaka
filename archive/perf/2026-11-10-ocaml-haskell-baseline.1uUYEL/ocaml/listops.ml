(* Library list pipeline: map, filter and fold with lambdas over a 2M-element range. *)
let workload () =
  List.fold_left
    (fun x y -> x + y)
    0
    (List.filter
       (fun x -> x mod 2 = 0)
       (List.map (fun x -> x * 3) (List.init 2000000 (fun i -> i + 1))))

let () = print_endline (string_of_int (workload ()))
