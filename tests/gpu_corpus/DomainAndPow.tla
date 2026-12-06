---- MODULE DomainAndPow ----
EXTENDS Naturals, FiniteSets
VARIABLES s, f, p
Init == s = 0 /\ f = [i \in 1..3 |-> 0] /\ p = 1
Step == s < 3 /\ s' = s + 1 /\ f' = [f EXCEPT ![1] = Cardinality(DOMAIN f)] /\ p' = 2 ^ s
Next == Step
Inv == p <= 8 /\ f[1] <= 3
====
