# META
source_lines=12
stages=TYPES
diagnostics=TYPES
# SOURCE
-- polymorphic combinators: pure HM inference, no prelude
id x = x
const x y = x
apply f x = f x
compose f g x = f (g x)
flip f x y = f y x
pair x y = (x, y)
fst3 (a, b) = a
snd3 (a, b) = b
swapT (a, b) = (b, a)
twice f x = f (f x)
on f g x y = f (g x) (g y)
# TYPES
id : a -> a
const : a -> b -> a
apply : (a -> <e> b) -> a -> <e> b
compose : (a -> <e> b) -> (c -> <e2> a) -> c -> <e2 | e> b
flip : (a -> <e> b -> <e2> c) -> b -> a -> <e | e2> c
pair : a -> b -> (a, b)
fst3 : (a, b) -> a
snd3 : (a, b) -> b
swapT : (a, b) -> (b, a)
twice : (a -> <e> a) -> a -> <e> a
on : (a -> <e> a -> <e2> b) -> (c -> <e3> a) -> c -> c -> <e3 | e | e2> b
