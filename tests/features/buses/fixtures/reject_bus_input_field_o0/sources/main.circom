pragma circom 2.2.3;

// A field of an input bus assigned inside its template (T3001).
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

template RejectBusInputField() {
    P input p;
    signal output o;
    p.x <== 3;
    o <== p.y;
}

component main = RejectBusInputField();
