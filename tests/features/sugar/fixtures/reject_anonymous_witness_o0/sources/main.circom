pragma circom 2.2.3;

// An anonymous component cannot be assigned with '<--'.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o <-- Mul()(a, a);
}

component main = T();
