pragma circom 2.2.3;

// A multiple substitution needs a tuple target.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o + 1 <== a;
}

component main = T();
