(* Mutable array loops: sieve of Eratosthenes below 10,000,000. *)
let rec mark arr j step n =
  if j < n then begin
    arr.(j) <- false;
    mark arr (j + step) step n
  end

let rec sieve arr i n =
  if i * i < n then begin
    if arr.(i) then mark arr (i * i) i n;
    sieve arr (i + 1) n
  end

let rec count_from arr i n acc =
  if i >= n then acc else count_from arr (i + 1) n (if arr.(i) then acc + 1 else acc)

let workload () =
  let n = 10000000 in
  let arr = Array.make n true in
  sieve arr 2 n;
  count_from arr 2 n 0

let () = print_endline (string_of_int (workload ()))
