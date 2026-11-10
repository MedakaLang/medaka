(* Strings and a String-keyed ordered map: join 200k words, split them, count each. *)
module SMap = Map.Make (String)

let rec mk_words n acc =
  if n = 0 then acc else mk_words (n - 1) (("w" ^ string_of_int (n * 7919 mod 5000)) :: acc)

let rec count ws m =
  match ws with
  | [] -> m
  | w :: rest ->
      count rest
        (SMap.update w (function None -> Some 1 | Some a -> Some (a + 1)) m)

let workload () =
  let text = String.concat " " (mk_words 200000 []) in
  let m = count (String.split_on_char ' ' text) SMap.empty in
  let weight = SMap.fold (fun k v a -> a + (v * String.length k)) m 0 in
  SMap.cardinal m + weight

let () = print_endline (string_of_int (workload ()))
