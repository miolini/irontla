---- MODULE NestedExceptAndGuards ----
EXTENDS Naturals
VARIABLES f, g, x, y, active
Init ==
  /\ f = [i \in 1..2 |-> 1]
  /\ g = [i \in 1..2 |-> {}]
  /\ x = 0
  /\ y = 0
  /\ active = 1
Step ==
  /\ f' = [[f EXCEPT ![1] = 0] EXCEPT ![2] = 1]
  /\ g' = [[g EXCEPT ![1] = @ \cup {1}] EXCEPT ![2] = @ \cup {2}]
  /\ x' = IF active = 1 /\ x < 3 THEN x + 1 ELSE x
  /\ y' = IF 3 > y THEN y + 1 ELSE y
  /\ active' = IF active = 1 THEN 0 ELSE 1
Next == Step
====
