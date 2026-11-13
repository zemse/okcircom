pragma circom 2.2.3;

// `===` between a bus and a signal (BU06).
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

template RejectBusEqualitySignal() {
    P input p;
    signal input s;
    signal output o;
    p === s;
    o <== 1;
}

component main = RejectBusEqualitySignal();
