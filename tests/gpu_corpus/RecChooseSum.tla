---- MODULE RecChooseSum ----
EXTENDS Naturals, FiniteSets
VARIABLES s, f
RECURSIVE CSum(_)
CSum(T) == IF T = {} THEN 0
           ELSE LET x == CHOOSE e \in T : TRUE IN x + CSum(T \ {x})
Init == s = 0 /\ f = 0
Step == s < 3 /\ s' = s + 1 /\ f' = CSum(1..3)
Next == Step
====
