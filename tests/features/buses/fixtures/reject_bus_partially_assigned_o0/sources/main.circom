pragma circom 2.2.3;

// A whole-bus assignment after one of its fields (T3001).
bus P() {
    signal x;
    signal y;
}

bus Q() {
    signal x;
    signal y;
}

bus V(n) {
    signal v[n];
}

template RejectBusPartiallyAssigned() {
    P input p;
    P output q;
    q.x <== p.x;
    q <== p;
}

component main = RejectBusPartiallyAssigned();
