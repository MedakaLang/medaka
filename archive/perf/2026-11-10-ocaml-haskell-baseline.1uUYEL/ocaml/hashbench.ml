(* The mapbench workload on the mutable hash table: 200k inserts, 200k lookups, one fold. *)
let next x = x * 48271 mod 2147483647

let rec fill n x m =
  if n > 0 then begin
    Hashtbl.replace m (x mod 100000) n;
    fill (n - 1) (next x) m
  end

let rec probe n x m acc =
  if n = 0 then acc
  else
    probe (n - 1) (next x) m
      (acc + (match Hashtbl.find_opt m (x mod 100000) with Some v -> v | None -> 0))

let rec sum_keys es acc =
  match es with
  | [] -> acc
  | (k, _) :: rest -> sum_keys rest (acc + k)

let workload () =
  let m = Hashtbl.create 16 in
  fill 200000 42 m;
  let hits = probe 200000 7 m 0 in
  let keys = sum_keys (Hashtbl.fold (fun k v l -> (k, v) :: l) m []) 0 in
  Hashtbl.length m + hits + keys

let () = print_endline (string_of_int (workload ()))
