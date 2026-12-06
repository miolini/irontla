---- MODULE TupleOfTuples ----
EXTENDS Naturals
VARIABLES s, f
Init == s = 0 /\ f = <<<<1, 2>>>>
Step == s < 2 /\ s' = s + 1 /\ f' = <<<<s + 1, 2>>>>
Next == Step
Inv == f[1][2] = 2 /\ f[1][1] <= 2
====
