pragma circom 2.2.3;

// A bus parameter unknown at constraint generation (T20467).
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

template RejectBusUnknownParameter() {
    signal input n;
    V(n) b;
    signal output o;
    o <== 1;
}

component main = RejectBusUnknownParameter();
