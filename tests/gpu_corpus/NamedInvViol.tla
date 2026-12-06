---- MODULE NamedInvViol ----
EXTENDS Naturals
VARIABLES x
Init == x = 0
Next == x < 3 /\ x' = x + 1
InvOk == x <= 5
InvBad == x < 2
====
