pragma circom 2.2.3;
template A() {
    signal input a;
    signal input b;
    signal output o;
    o <== a * b;
}
template T() {
    signal input a;
    signal output {binary} o;
    component c = A();
    c.a <== a;
    o <== a;
}
component main = T();
