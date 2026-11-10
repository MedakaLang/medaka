-- Tail-recursive integer loops with division and remainder; no heap allocation.
steps :: Int -> Int -> Int
steps n acc
  | n == 1 = acc
  | n `rem` 2 == 0 = steps (n `quot` 2) (acc + 1)
  | otherwise = steps (3 * n + 1) (acc + 1)

loop :: Int -> Int -> Int
loop i acc = if i == 0 then acc else loop (i - 1) (acc + steps i 0)

workload :: () -> Int
workload _ = loop 1000000 0

main :: IO ()
main = putStrLn (show (workload ()))
