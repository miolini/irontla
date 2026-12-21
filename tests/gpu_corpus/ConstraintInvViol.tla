---- MODULE ConstraintInvViol ----
EXTENDS Naturals
VARIABLE x
Init == x = 0
Next == x' \in {0, (x + 1) % 4}
Safe == x # 2
Limit == x < 2
====
