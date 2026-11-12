pragma circom 2.2.3;

// Positional inputs must match the template inputs one to one.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o <== Mul()(a);
}

component main = T();
