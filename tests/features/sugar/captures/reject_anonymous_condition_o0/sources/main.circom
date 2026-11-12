pragma circom 2.2.3;

// An anonymous component cannot be a condition.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    if (Mul()(a, a) == 1) { o <== a; } else { o <== 0; }
}

component main = T();
