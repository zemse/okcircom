pragma circom 2.2.3;

template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

// An anonymous component in a loop whose bound is a signal: constraints under an unknown condition.
template T() {
    signal input a;
    signal input n;
    signal output o;
    signal m;
    for (var i = 0; i < n; i++) {
        m <== Mul()(a, i);
    }
    o <== m;
}

component main = T();
