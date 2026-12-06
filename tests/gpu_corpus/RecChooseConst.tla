---- MODULE RecChooseConst ----
EXTENDS Naturals, FiniteSets
CONSTANT P
VARIABLES s, f
RECURSIVE CSum(_)
CSum(T) == IF T = {} THEN 0
           ELSE LET x == CHOOSE e \in T : TRUE IN x + CSum(T \ {x})
Init == s = 0 /\ f = 0
Step == s < 2 /\ s' = s + 1 /\ f' = CSum(P)
Next == Step
Inv == s > 0 => f = 3
====
