---- MODULE FuncOfFuncs ----
EXTENDS Naturals
VARIABLES s, f
Init == s = 0 /\ f = [i \in 1..2 |-> [j \in 1..2 |-> 0]]
Step == s < 2 /\ s' = s + 1 /\ f' = [i \in 1..2 |-> [j \in 1..2 |-> s + 1]]
Next == Step
Inv == f[1][1] = s /\ f[2][2] = s
====
