-- Process and runtime start-up floor: no work.
workload :: () -> Int
workload _ = 0

main :: IO ()
main = putStrLn (show (workload ()))
