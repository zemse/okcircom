pragma circom 2.2.3;
template T(n) {
    signal input {max} a;
    signal output o;
    signal unused;
    o <== a * a;
}
template Main() {
    signal input x;
    signal output o;
    signal {max} t;
    t.max = 7;
    t <== x;
    component c = T(3);
    c.a <== t;
    o <== c.o;
}
component main = Main();
