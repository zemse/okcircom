pragma circom 2.2.3;

// The anonymous component's template must exist.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    o <== Missing()(a, a);
}

component main = T();
