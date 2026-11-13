pragma circom 2.2.3;

template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

// The first cell of an array chosen under an unknown condition is NonQuadratic.
template T() {
    signal input c;
    signal input a;
    signal output o;
    var pick[2] = c == 0 ? [1, 2] : [3, 4];
    o <== pick[0] * a;
}

component main = T();
