---- MODULE StutterUnionNat ----
EXTENDS Integers
VARIABLES f
Init == f = [i \in 1..2 |-> {}]
Step == \E i \in 1..2 : f' = [f EXCEPT ![i] = @ \cup {i}]
Next == [Step]_f
Inv == (UNION {f[i] : i \in 1..2}) \subseteq {1, 2}
====
