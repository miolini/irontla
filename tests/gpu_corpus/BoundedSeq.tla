---- MODULE BoundedSeq ----
EXTENDS Naturals, Sequences
VARIABLES q, h
Init == q = <<>> /\ h = 0
Push == Len(q) < 3 /\ \E v \in 1..2 : q' = Append(q, v) /\ h' = h
Pop  == q /= <<>> /\ h' = Head(q) /\ q' = Tail(q)
Next == Push \/ Pop
Inv == Len(q) <= 3 /\ (Len(q) > 0 => q[1] = Head(q))
====
