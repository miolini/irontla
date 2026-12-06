---- MODULE RecordState ----
EXTENDS Naturals
VARIABLES f
Init == f = [a |-> 0, b |-> 1]
Step == f.a < 2 /\ f' = [f EXCEPT !.a = f.a + 1]
Next == Step
Inv == f.a <= 2 /\ f.b = 1
====
