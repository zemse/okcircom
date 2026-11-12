pragma circom 2.2.3;

// An anonymous component statement cannot drop an output.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    Mul()(a, a);
}

component main = T();
