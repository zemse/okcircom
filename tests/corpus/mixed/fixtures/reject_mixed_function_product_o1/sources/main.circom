pragma circom 2.2.3;

template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

// A function result in a loop makes a product of three signals.
function square(x) {
    return x * x;
}

template T(n) {
    signal input a[n];
    signal output o[n];
    signal t[n];
    for (var i = 0; i < n; i++) {
        t[i] <== Mul()(a[i], 1);
        o[i] <== square(a[i]) * t[i];
    }
}

component main = T(2);
