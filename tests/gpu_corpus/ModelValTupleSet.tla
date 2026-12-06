---- MODULE ModelValTupleSet ----
EXTENDS Naturals
CONSTANTS a1, a2, v1, v2
Acceptor == {a1, a2}
Value == {v1, v2}
Ballot == 0..0
VARIABLES votes
Init == votes = [a \in Acceptor |-> {}]
Vote(a, b, v) == votes' = [votes EXCEPT ![a] = @ \cup {<<b, v>>}]
Next == \E a \in Acceptor, b \in Ballot, v \in Value : Vote(a, b, v)
Spec == Init /\ [][Next]_votes
TypeOK == votes \in [Acceptor -> SUBSET (Ballot \X Value)]
Prop == []TypeOK
====
