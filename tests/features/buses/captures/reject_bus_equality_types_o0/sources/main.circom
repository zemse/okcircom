pragma circom 2.2.3;

// `===` between buses of different types (BU05).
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

template RejectBusEqualityTypes() {
    P input p;
    Q input q;
    signal output o;
    p === q;
    o <== 1;
}

component main = RejectBusEqualityTypes();
