pragma circom 2.2.3;

// A parameterized bus declared without arguments (BU01).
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

template RejectBusWrongArguments() {
    V input v;
    signal output o;
    o <== v.v[0];
}

component main = RejectBusWrongArguments();
