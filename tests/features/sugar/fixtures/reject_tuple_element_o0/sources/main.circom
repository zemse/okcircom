pragma circom 2.2.3;

// The receiving tuple holds signals, variables or '_'.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    signal output p;
    (o + 1, p) <== (a, a);
}

component main = T();
