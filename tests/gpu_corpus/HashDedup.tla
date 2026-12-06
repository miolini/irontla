---- MODULE HashDedup ----
EXTENDS Integers
VARIABLES a, b, c, d, e, f, g, h
Init == a = 0 /\ b = 0 /\ c = 0 /\ d = 0 /\ e = 0 /\ f = 0 /\ g = 0 /\ h = 0
Next ==
  \/ (a < 1 /\ a' = a + 1 /\ UNCHANGED <<b,c,d,e,f,g,h>>)
  \/ (b < 1 /\ b' = b + 1 /\ UNCHANGED <<a,c,d,e,f,g,h>>)
  \/ (c < 1 /\ c' = c + 1 /\ UNCHANGED <<a,b,d,e,f,g,h>>)
  \/ (d < 1 /\ d' = d + 1 /\ UNCHANGED <<a,b,c,e,f,g,h>>)
  \/ (e < 1 /\ e' = e + 1 /\ UNCHANGED <<a,b,c,d,f,g,h>>)
  \/ (f < 1 /\ f' = f + 1 /\ UNCHANGED <<a,b,c,d,e,g,h>>)
  \/ (g < 1 /\ g' = g + 1 /\ UNCHANGED <<a,b,c,d,e,f,h>>)
  \/ (h < 1 /\ h' = h + 1 /\ UNCHANGED <<a,b,c,d,e,f,g>>)
  \/ UNCHANGED <<a,b,c,d,e,f,g,h>>
Inv == a + b + c + d + e + f + g + h <= 8
====
