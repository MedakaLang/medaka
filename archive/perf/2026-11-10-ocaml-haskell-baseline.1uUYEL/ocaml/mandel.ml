(* Float arithmetic: Mandelbrot escape counts summed over a 600 x 600 grid. *)
let rec escape zr zi cr ci k =
  if k = 0 then 0
  else if zr *. zr +. zi *. zi > 4.0 then k
  else escape (zr *. zr -. zi *. zi +. cr) (2.0 *. zr *. zi +. ci) cr ci (k - 1)

let rec row cr ci dx n acc =
  if n = 0 then acc
  else row (cr +. dx) ci dx (n - 1) (acc + escape 0.0 0.0 cr ci 255)

let rec grid cr_lo ci dx dy w h acc =
  if h = 0 then acc
  else grid cr_lo (ci +. dy) dx dy w (h - 1) (acc + row cr_lo ci dx w 0)

let workload () = grid (0.0 -. 2.0) (0.0 -. 1.5) 0.005 0.005 600 600 0

let () = print_endline (string_of_int (workload ()))
