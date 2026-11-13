pragma circom 2.2.3;

// A whole bus read before all its fields are assigned (T3001).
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

template RejectBusUninitialized() {
    P input p;
    P m;
    P output q;
    m.x <== p.x;
    q <== m;
}

component main = RejectBusUninitialized();
