-- Interface-polymorphic code written once and run at two types.
data V2 = V2 !Int !Int

class Vec a where
  add :: a -> a -> a
  dot :: a -> a -> Int
  scaleBy :: Int -> a -> a

instance Vec Int where
  add a b = a + b
  dot a b = a * b
  scaleBy k a = k * a

instance Vec V2 where
  add (V2 a b) (V2 c d) = V2 (a + c) (b + d)
  dot (V2 a b) (V2 c d) = a * c + b * d
  scaleBy k (V2 a b) = V2 (k * a) (k * b)

step :: Vec a => a -> a -> Int -> a
step acc x k = add acc (scaleBy (k `rem` 7) x)

norm :: Vec a => a -> Int
norm v = dot v v `rem` 1000003

run :: Vec a => a -> a -> Int -> Int -> Int
run acc x n total =
  if n == 0
    then total
    else
      let acc2 = step acc x n
       in run acc2 x (n - 1) ((total + norm acc2) `rem` 1000003)

workload :: () -> Int
workload _ = run (0 :: Int) 3 5000000 0 + run (V2 0 0) (V2 3 5) 5000000 0

main :: IO ()
main = putStrLn (show (workload ()))
