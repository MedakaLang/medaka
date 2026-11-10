-- A fresh closure capturing a loop variable, applied through a higher-order function.
apply :: (Int -> Int) -> Int -> Int
apply f x = f x

compose :: (Int -> Int) -> (Int -> Int) -> Int -> Int
compose f g x = f (g x)

go :: Int -> Int -> Int
go n acc =
  if n == 0
    then acc
    else go (n - 1) (apply (compose (\y -> y + n) (\y -> y `rem` 1000003)) acc)

workload :: () -> Int
workload _ = go 30000000 0

main :: IO ()
main = putStrLn (show (workload ()))
