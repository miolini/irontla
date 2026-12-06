---- MODULE SpanOnSet ----
EXTENDS Naturals
VARIABLES S
Init == S = {}
Next == \E x \in 1..4 : x <= 2 /\ S' = S \cup {x}
====
