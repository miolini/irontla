---- MODULE LambdaHigherOrder ----
EXTENDS Naturals
VARIABLES s, f
Ap(g) == g(1)
Inc(x) == x + 1
Init == s = 0 /\ f = 0
Step == s < 2 /\ s' = s + 1 /\ f' = Ap(LAMBDA x : x + s) + Ap(Inc)
Next == Step
Inv == s > 0 => f = 2 + s
====
