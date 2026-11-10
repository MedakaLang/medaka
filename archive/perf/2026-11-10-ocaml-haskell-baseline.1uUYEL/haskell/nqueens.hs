-- Backtracking search over lists: count the solutions to 12 queens.
safe :: Int -> Int -> [Int] -> Bool
safe q d qs = case qs of
  [] -> True
  (x : rest) -> not (x == q) && not (x == q + d) && not (x == q - d) && safe q (d + 1) rest

solve :: Int -> Int -> [Int] -> Int
solve n k qs = if k == 0 then 1 else tryCols n k qs 1 0

tryCols :: Int -> Int -> [Int] -> Int -> Int -> Int
tryCols n k qs c acc =
  if c > n
    then acc
    else tryCols n k qs (c + 1) (if safe c 1 qs then acc + solve n (k - 1) (c : qs) else acc)

workload :: () -> Int
workload _ = solve 12 12 []

main :: IO ()
main = putStrLn (show (workload ()))
