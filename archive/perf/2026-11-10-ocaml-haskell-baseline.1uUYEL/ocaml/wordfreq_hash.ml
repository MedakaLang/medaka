(* The wordfreq workload on the mutable hash table. *)
let rec mk_words n acc =
  if n = 0 then acc else mk_words (n - 1) (("w" ^ string_of_int (n * 7919 mod 5000)) :: acc)

let rec count ws m =
  match ws with
  | [] -> ()
  | w :: rest ->
      let c = match Hashtbl.find_opt m w with Some v -> v | None -> 0 in
      Hashtbl.replace m w (c + 1);
      count rest m

let rec weigh es acc =
  match es with
  | [] -> acc
  | (k, v) :: rest -> weigh rest (acc + (v * String.length k))

let workload () =
  let text = String.concat " " (mk_words 200000 []) in
  let m = Hashtbl.create 16 in
  count (String.split_on_char ' ' text) m;
  Hashtbl.length m + weigh (Hashtbl.fold (fun k v l -> (k, v) :: l) m []) 0

let () = print_endline (string_of_int (workload ()))
