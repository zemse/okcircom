pragma circom 2.2.0;

bus B(n) {
    signal x[n];
}

template A() {
    B(1) input b;
    B(b) input c;
    signal output o;
    o <== b.x[0];
}

component main = A();
