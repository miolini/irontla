---- MODULE EuclideanMod ----
EXTENDS Integers
VARIABLES x, y
Init == x = 0 /\ y = 0
Next ==
  \/ (x < 3 /\ x' = x + 1 /\ y' = (x - 1) % 3)
  \/ (x = 3 /\ UNCHANGED <<x, y>>)
TypeOK == x \in Nat /\ y \in 0..2
====
