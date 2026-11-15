pragma circom 2.2.3;
bus B() {
    signal x;
}
bus C() {
    signal x;
}
template T() {
    signal input a;
    signal output o;
    B() b[2];
    C() c;
    b[0] <== c;
    o <== a;
}
component main = T();
