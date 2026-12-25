let () =
  let words = List.init 1000000 (fun i -> "word" ^ string_of_int ((i+1) mod 5000)) in
  let t0 = Sys.time () in
  let m = Hashtbl.create 16 in
  List.iter (fun w -> Hashtbl.replace m w ((try Hashtbl.find m w with Not_found -> 0) + 1)) words;
  let t1 = Sys.time () in
  Printf.printf "%d hash %.3f\n" (Hashtbl.length m) (t1 -. t0)
