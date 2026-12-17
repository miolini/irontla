---- MODULE TupleFilterCard ----
EXTENDS Integers, FiniteSets

CONSTANTS A, B
VARIABLES f

Pairs == A \X B
Init == f = [a \in A |-> [b \in B |-> 0]]
Next == \E a \in A, b \in B :
            /\ f[a][b] < 1
            /\ f' = [f EXCEPT ![a][b] = 1]

TypeOK == f \in [A -> [B -> 0..1]]
CountOk == Cardinality({<<a, b>> \in Pairs : f[a][b] = 1}) <= 4
====
