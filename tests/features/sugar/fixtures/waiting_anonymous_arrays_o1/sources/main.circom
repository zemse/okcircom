pragma circom 2.2.3;

// Anonymous components with array inputs and outputs (B17, B19).
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template Sum(n) {
    signal input in[n];
    signal output out[2];
    var s = 0;
    for (var i = 0; i < n; i++) {
        s += in[i];
    }
    out[0] <== s;
    out[1] <== in[0] * in[1];
}
template T() {
    signal input a[3];
    signal output o[2];
    o <== Sum(3)(a);
}

component main = T();
