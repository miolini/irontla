---- MODULE SetOfSets ----
EXTENDS Naturals, FiniteSets
VARIABLES f
Init == f = {{}}
Step == f' = f \cup {{1}}
Next == Step
Inv == Cardinality(f) <= 2 /\ {} \in f
====
