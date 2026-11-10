(* Interface-polymorphic code written once and run at two types. *)
type v2 = V2 of int * int

module type VEC = sig
  type t

  val add : t -> t -> t
  val dot : t -> t -> int
  val scale_by : int -> t -> t
end

module IntVec : VEC with type t = int = struct
  type t = int

  let add a b = a + b
  let dot a b = a * b
  let scale_by k a = k * a
end

module V2Vec : VEC with type t = v2 = struct
  type t = v2

  let add (V2 (a, b)) (V2 (c, d)) = V2 (a + c, b + d)
  let dot (V2 (a, b)) (V2 (c, d)) = (a * c) + (b * d)
  let scale_by k (V2 (a, b)) = V2 (k * a, k * b)
end

module Run (V : VEC) = struct
  let step acc x k = V.add acc (V.scale_by (k mod 7) x)
  let norm v = V.dot v v mod 1000003

  let rec run acc x n total =
    if n = 0 then total
    else
      let acc2 = step acc x n in
      run acc2 x (n - 1) ((total + norm acc2) mod 1000003)
end

module RunInt = Run (IntVec)
module RunV2 = Run (V2Vec)

let workload () = RunInt.run 0 3 5000000 0 + RunV2.run (V2 (0, 0)) (V2 (3, 5)) 5000000 0

let () = print_endline (string_of_int (workload ()))
