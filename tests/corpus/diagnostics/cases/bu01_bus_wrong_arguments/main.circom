pragma circom 2.2.0;

bus B(n) {
    signal x[n];
}

template A() {
    B(1, 2) input b;
    signal output o;
    o <== b.x[0];
}

component main = A();
