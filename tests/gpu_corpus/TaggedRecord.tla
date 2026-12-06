---- MODULE TaggedRecord ----
EXTENDS Naturals
VARIABLES x, s
top == [top |-> "top"]
NoStutter(A) == (s = top) /\ A /\ (s' = s)
Inc(d) == x < 2 /\ x' = x + d
Init == x = 0 /\ s = top
Enter == s = top /\ x = 1 /\ x' = 1 /\ s' = [id |-> "go", val |-> 2]
Step == s # top /\ x' = x /\ s' = IF s.val = 1 THEN top ELSE [s EXCEPT !.val = s.val - 1]
Next == NoStutter(Inc(1)) \/ Enter \/ Step
TypeOK == x \in 0..2 /\ s \in {top} \cup [id : {"go"}, val : 1..2]
====
