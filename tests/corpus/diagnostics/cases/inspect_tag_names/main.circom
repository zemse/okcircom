pragma circom 2.2.3;
template T() {
    signal input {zed, alpha} a;
    signal output o;
    signal unused;
    o <== a * a;
}
template Main() {
    signal input x;
    signal output o;
    signal {zed, alpha} t;
    t.zed = 7;
    t <== x;
    component c = T();
    c.a <== t;
    o <== c.o;
}
component main = Main();
