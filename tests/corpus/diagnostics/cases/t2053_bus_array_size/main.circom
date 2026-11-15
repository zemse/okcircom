pragma circom 2.2.0;

bus B() {
    signal x;
}

template A() {
    B() input b;
    signal output o[b];
    o[0] <== b.x;
}

component main = A();
