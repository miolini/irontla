---- MODULE SetSubViol ----
EXTENDS Naturals
VARIABLES S, T
Init == S = {} /\ T = {}
AddS == S' = S \cup {1} /\ T' = T
AddT == T' = T \cup {2} /\ S' = S
Next == AddS \/ AddT
Inv == (S \cup T) \subseteq S
====
