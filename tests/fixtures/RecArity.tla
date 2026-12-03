---------------------------- MODULE RecArity ----------------------------
EXTENDS Naturals, FiniteSets
CONSTANT S
RECURSIVE SumCount
SumCount(T) == IF T = {} THEN 0
               ELSE LET x == CHOOSE e \in T : TRUE
                    IN 1 + SumCount(T \ {x})
VARIABLES v
vars == <<v>>
Init == v = 0
Next == v' = v
Spec == Init /\ [][Next]_vars
Inv == SumCount(S) = 1
========================================================================
