pragma circom 2.2.3;

// A tuple cannot be an operand.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o <== (a, a) * 2;
}

component main = T();
