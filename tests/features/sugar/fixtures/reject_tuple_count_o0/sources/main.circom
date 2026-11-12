pragma circom 2.2.3;

// Both tuples need the same number of elements.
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
    (o, p) <== (a, a, a);
}

component main = T();
