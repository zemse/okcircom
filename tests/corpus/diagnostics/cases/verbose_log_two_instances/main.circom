pragma circom 2.2.3;
template A(n) {
    signal input a;
    signal output o;
    log("A", n);
    o <== a * n;
}
template T() {
    signal input a;
    signal output o;
    component x = A(1);
    component y = A(2);
    component z = A(1);
    x.a <== a;
    y.a <== x.o;
    z.a <== y.o;
    o <== z.o;
}
component main = T();
