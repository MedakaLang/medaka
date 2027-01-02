An instance whose head uses a type alias inside an argument of the same alias,
such as `impl K (L (L Int))` with `type L a = List a`, is now found. Every use
of it was refused with "no instance" before.
