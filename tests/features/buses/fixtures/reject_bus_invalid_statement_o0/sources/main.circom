pragma circom 2.2.3;

// A substitution inside a bus definition (T2052).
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

bus W() {
    signal x;
    x <== 1;
}

template RejectBusInvalidStatement() {
    W input w;
    signal output o;
    o <== w.x;
}

component main = RejectBusInvalidStatement();
