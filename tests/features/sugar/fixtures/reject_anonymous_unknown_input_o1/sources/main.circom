pragma circom 2.2.3;

// Every named input must be an input of the template.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o <== Mul()(x <== a, z <== a);
}

component main = T();
