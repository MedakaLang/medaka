-- Hand-written list recursion: build a 1000-element list and sum it, 20000 times.
build :: Int -> [Int] -> [Int]
build n acc = if n == 0 then acc else build (n - 1) (n : acc)

sumList :: Int -> [Int] -> Int
sumList acc xs = case xs of
  [] -> acc
  (y : rest) -> sumList (acc + y) rest

loop :: Int -> Int -> Int
loop acc k = if k == 0 then acc else loop (acc + sumList 0 (build 1000 [k])) (k - 1)

workload :: () -> Int
workload _ = loop 0 20000

main :: IO ()
main = putStrLn (show (workload ()))
