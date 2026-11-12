pragma circom 2.2.3;

// Named inputs only take '<=='.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o <== Mul()(x <== a, y <-- a);
}

component main = T();
