pragma circom 2.2.3;
template T(n) {
    signal input {max} a;
    signal input b;
    signal input {min} c;
    signal output o;
    signal unused;
    o <== a * b + c;
}
template Main() {
    signal input x;
    signal output o;
    signal {max} t;
    t.max = 7;
    t <== x;
    signal {min} u;
    u.min = 2;
    u <== x;
    component c = T(3);
    c.a <== t;
    c.b <== x;
    c.c <== u;
    o <== c.o;
}
component main = Main();
