-- Persistent ordered map with Int keys: 200k inserts, 200k lookups, one fold.
import Data.List (foldl')
import qualified Data.Map.Strict as M

next :: Int -> Int
next x = x * 48271 `rem` 2147483647

fill :: Int -> Int -> M.Map Int Int -> M.Map Int Int
fill n x m = if n == 0 then m else fill (n - 1) (next x) (M.insert (x `rem` 100000) n m)

probe :: Int -> Int -> M.Map Int Int -> Int -> Int
probe n x m acc =
  if n == 0
    then acc
    else probe (n - 1) (next x) m (acc + M.findWithDefault 0 (x `rem` 100000) m)

workload :: () -> Int
workload _ =
  let m = fill 200000 42 M.empty
      hits = probe 200000 7 m 0
      keys = M.foldlWithKey' (\a k _ -> a + k) 0 m
   in M.size m + hits + keys

main :: IO ()
main = putStrLn (show (workload ()))
