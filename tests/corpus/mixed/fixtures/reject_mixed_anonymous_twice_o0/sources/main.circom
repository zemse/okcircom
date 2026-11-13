pragma circom 2.2.3;

template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

// Two passes of a loop assign the same signal through anonymous components.
template T() {
    signal input a;
    signal output o;
    for (var i = 0; i < 2; i++) {
        o <== Mul()(a, i);
    }
}

component main = T();
