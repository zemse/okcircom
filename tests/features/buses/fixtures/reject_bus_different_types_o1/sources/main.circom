pragma circom 2.2.3;

// A bus assigned to a bus of another type (T2059).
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

template RejectBusDifferentTypes() {
    P input p;
    Q output q;
    q <== p;
}

component main = RejectBusDifferentTypes();
