-- Calls and integer arithmetic; no heap allocation.
fib :: Int -> Int
fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)

workload :: () -> Int
workload _ = fib 38

main :: IO ()
main = putStrLn (show (workload ()))
