pragma circom 2.2.3;

// The main component is a template call.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o <== a;
}

component main = parallel T();
