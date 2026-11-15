pragma circom 2.2.3;
template A(n) {
    signal input a;
    signal output o;
    signal spare;
    o <== a * n;
}
template T() {
    signal input a;
    signal output o;
    component x = A(1);
    component y = A(2);
    x.a <== a;
    y.a <== x.o;
    o <== y.o;
}
component main = T();
