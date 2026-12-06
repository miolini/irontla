---- MODULE SymmetryUnsupported ----
EXTENDS Naturals
CONSTANT P
VARIABLES x
Sym == Permutations(P)
Init == x \in P
Next == x' \in P
====
