pragma circom 2.2.3;

// A member that is neither a field nor a tag of the bus (T2048).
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

template RejectBusUnknownField() {
    P input p;
    signal output o;
    o <== p.z;
}

component main = RejectBusUnknownField();
