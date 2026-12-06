---- MODULE StringConcat ----
EXTENDS Naturals, Sequences
VARIABLES s, f
Init == s = 0 /\ f = "a"
Step == s < 2 /\ s' = s + 1 /\ f' = f \o "b"
Next == Step
Inv == (s = 1 => f = "ab") /\ (s = 2 => f = "abb")
====
