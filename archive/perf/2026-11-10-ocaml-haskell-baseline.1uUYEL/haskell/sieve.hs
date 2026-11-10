-- Mutable array loops: sieve of Eratosthenes below 10,000,000.
import Control.Monad (when)
import Control.Monad.ST (ST)
import Data.Array.ST (STUArray, newArray, readArray, runSTUArray, writeArray)
import Data.Array.Unboxed (UArray, (!))

mark :: STUArray s Int Bool -> Int -> Int -> Int -> ST s ()
mark arr j step n =
  when (j < n) $ do
    writeArray arr j False
    mark arr (j + step) step n

sieve :: STUArray s Int Bool -> Int -> Int -> ST s ()
sieve arr i n =
  when (i * i < n) $ do
    v <- readArray arr i
    when v (mark arr (i * i) i n)
    sieve arr (i + 1) n

countFrom :: UArray Int Bool -> Int -> Int -> Int -> Int
countFrom arr i n acc =
  if i >= n then acc else countFrom arr (i + 1) n (if arr ! i then acc + 1 else acc)

workload :: () -> Int
workload _ =
  let n = 10000000
      arr = runSTUArray $ do
        a <- newArray (0, n - 1) True
        sieve a 2 n
        return a
   in countFrom arr 2 n 0

main :: IO ()
main = putStrLn (show (workload ()))
