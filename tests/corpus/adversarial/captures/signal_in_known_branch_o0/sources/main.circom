pragma circom 2.2.3;

template T(n) {
    signal input a;
    signal output o;
    if (n > 0) {
        signal t;
        t <== a * a;
    }
    o <== a;
}

component main = T(1);
