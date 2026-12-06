---- MODULE SetOfRecords ----
EXTENDS Naturals, FiniteSets
VARIABLES f
Init == f = {}
Step == f' = f \cup {[a |-> 1]}
Next == Step
Inv == Cardinality(f) <= 1
====
