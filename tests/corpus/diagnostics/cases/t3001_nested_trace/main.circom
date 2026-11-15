pragma circom 2.2.3;
template Inner() {
    signal input a;
    signal output o;
    o <== a * a * a;
}
template Middle() {
    signal input a;
    signal output o;
    component i = Inner();
    i.a <== a;
    o <== i.o;
}
template T() {
    signal input a;
    signal output o;
    component m = Middle();
    m.a <== a;
    o <== m.o;
}
component main = T();
