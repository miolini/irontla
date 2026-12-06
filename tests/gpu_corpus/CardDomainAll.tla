---- MODULE CardDomainAll ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLES r, q, c
Init == r = [a |-> 0, b |-> 1] /\ q = <<>> /\ c = 0
Step == Len(q) < 2 /\ r' = r /\ q' = Append(q, 1) /\ c' = Cardinality(DOMAIN r) + Cardinality(DOMAIN q) + Cardinality(DOMAIN [i \in 1..2 |-> 0])
Next == Step
Inv == c <= 6
====
