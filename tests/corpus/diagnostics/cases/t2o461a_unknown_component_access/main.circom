pragma circom 2.2.3;
template A() {
    signal input a;
    signal output o;
    o <== a;
}
template T() {
    signal input a;
    signal output o;
    component c[2];
    c[0] = A();
    c[1] = A();
    var i = 0;
    if (a == 0) { i = 1; }
    c[i].a <== a;
    o <== a;
}
component main = T();
