pragma circom 2.2.3;

// An anonymous component cannot be constrained with '==='.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    Mul()(a, a) === a;
}

component main = T();
