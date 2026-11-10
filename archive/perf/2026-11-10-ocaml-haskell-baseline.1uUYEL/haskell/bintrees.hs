-- Short-lived ADT allocation: build and walk many full binary trees.
data Tree = Leaf | Node !Tree !Tree

make :: Int -> Tree
make d = if d == 0 then Node Leaf Leaf else Node (make (d - 1)) (make (d - 1))

check :: Tree -> Int
check t = case t of
  Leaf -> 0
  Node l r -> 1 + check l + check r

loop :: Int -> Int -> Int -> Int
loop d n acc = if n == 0 then acc else loop d (n - 1) (acc + check (make d))

workload :: () -> Int
workload _ = loop 16 100 0

main :: IO ()
main = putStrLn (show (workload ()))
