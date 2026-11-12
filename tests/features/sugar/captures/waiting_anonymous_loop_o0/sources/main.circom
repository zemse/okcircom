pragma circom 2.2.3;

// Anonymous components in a loop become an anonymous component array (B16, B19).
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    signal m[3];
    var acc = 0;
    for (var i = 0; i < 3; i++) {
        m[i] <== Mul()(a, i + 1);
        acc += m[i];
    }
    o <== acc;
}

component main = T();
