pragma circom 2.2.3;

// A receiving tuple needs a tuple value.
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
    (o, p) <== a;
}

component main = T();
