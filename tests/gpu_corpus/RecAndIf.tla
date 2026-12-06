---- MODULE RecAndIf ----
EXTENDS Naturals
VARIABLES s, f, c, tot
RECURSIVE F(_)
F(n) == IF n = 0 THEN 0 ELSE 1 + F(n - 1)
RECURSIVE SumSet(_)
SumSet(S) == IF S = {} THEN 0 ELSE LET x == CHOOSE y \in S : TRUE IN x + SumSet(S \ {x})
Init == s = 1 /\ f = [i \in 1..2 |-> {}] /\ c = 0 /\ tot = 0
Step ==
  /\ s \in 1..2
  /\ f' = IF f[s] = {} THEN [f EXCEPT ![s] = {1, 2}] ELSE f
  /\ c' = F(3)
  /\ tot' = SumSet(f[s])
  /\ s' = IF s = 1 THEN 2 ELSE 1
Next == Step
Inv == c \in 0..3 /\ tot \in 0..3
====
