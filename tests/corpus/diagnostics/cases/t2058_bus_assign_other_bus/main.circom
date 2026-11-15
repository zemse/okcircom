pragma circom 2.2.0;

bus P() {
    signal x;
}

bus Q() {
    signal y;
}

template A() {
    P() input p[2];
    Q() q;
    q <== p;
    signal output o;
    o <== p[0].x;
}

component main = A();
