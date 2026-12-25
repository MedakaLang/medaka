let () = let words = List.init 1000000 (fun i -> "word" ^ string_of_int ((i+1) mod 5000)) in Printf.printf "%d\n" (List.length words)
