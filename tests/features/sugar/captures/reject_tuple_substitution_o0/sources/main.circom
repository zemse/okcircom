pragma circom 2.2.3;

// A single target cannot receive a tuple.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o <== (a, a);
}

component main = T();
