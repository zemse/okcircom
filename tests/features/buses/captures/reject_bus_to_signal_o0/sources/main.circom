pragma circom 2.2.3;

// A bus assigned to a signal (T2059).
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

template RejectBusToSignal() {
    P input p;
    signal output o;
    o <== p;
}

component main = RejectBusToSignal();
