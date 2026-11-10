-- Library list pipeline: map, filter and fold with lambdas over a 2M-element range.
import Data.List (foldl')

workload :: () -> Int
workload _ =
  foldl' (\x y -> x + y) 0 (filter (\x -> x `rem` 2 == 0) (map (\x -> x * 3) [1 .. 2000000]))

main :: IO ()
main = putStrLn (show (workload ()))
