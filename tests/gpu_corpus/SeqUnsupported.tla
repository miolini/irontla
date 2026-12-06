---- MODULE SeqUnsupported ----
EXTENDS Naturals, Sequences
VARIABLES q
Init == q = <<>>
Next == Len(q) < 2 /\ q' = Append(q, 1)
====
