# META
source_lines=10
stages=TYPES_USER
# SOURCE
identity x = x
konst x _ = x
flip f b a = f a b

main : <IO> Unit
main =
  println (identity 42)
  println (identity "hello")
  println (konst 10 "ignored")
  println (flip konst "ignored" 99)
# TYPES_USER
identity : a -> a
konst : a -> b -> a
flip : (a -> <e> b -> <e2> c) -> b -> a -> <e | e2> c
main : <IO> Unit
