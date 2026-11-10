(* Persistent ordered map with Int keys: 200k inserts, 200k lookups, one fold. *)
module IMap = Map.Make (Int)

let next x = x * 48271 mod 2147483647

let rec fill n x m =
  if n = 0 then m else fill (n - 1) (next x) (IMap.add (x mod 100000) n m)

let rec probe n x m acc =
  if n = 0 then acc
  else
    probe (n - 1) (next x) m
      (acc + (match IMap.find_opt (x mod 100000) m with Some v -> v | None -> 0))

let workload () =
  let m = fill 200000 42 IMap.empty in
  let hits = probe 200000 7 m 0 in
  let keys = IMap.fold (fun k _ a -> a + k) m 0 in
  IMap.cardinal m + hits + keys

let () = print_endline (string_of_int (workload ()))
