pragma circom 2.2.3;

// Buses of one definition with different parameters (T3001).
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

bus U(n) {
    signal v[2];
}

template RejectBusDifferentInstances() {
    U(1) input a;
    U(2) b;
    signal output o;
    b <== a;
    o <== b.v[0];
}

component main = RejectBusDifferentInstances();
