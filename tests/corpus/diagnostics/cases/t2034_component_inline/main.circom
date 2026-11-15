pragma circom 2.2.3;
template A() {
    signal input a;
}
template T() {
    signal input a;
    signal output o;
    component c = A();
    var x[2] = [c, c];
    o <== a * a;
}
component main = T();
