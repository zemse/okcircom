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
    c[0].a <== a;
    c[1].a <== a;
    var x = c;
    o <== c[0].o * c[1].o;
}
component main = T();
