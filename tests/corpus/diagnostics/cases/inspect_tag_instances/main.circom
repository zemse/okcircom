pragma circom 2.2.3;
template T(n) {
    signal input {max} a[2];
    signal output o;
    signal unused;
    o <== a[0] * a[1];
}
template Main() {
    signal input x;
    signal output o[2];
    signal {max} t[2];
    t.max = 7;
    t[0] <== x;
    t[1] <== x;
    signal {max} u[2];
    u.max = 8;
    u[0] <== x;
    u[1] <== x;
    component c = T(3);
    c.a <== t;
    o[0] <== c.o;
    component d = T(3);
    d.a <== u;
    o[1] <== d.o;
}
component main = Main();
