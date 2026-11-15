pragma circom 2.2.3;
bus B() {
    signal x;
}
template T() {
    signal input a;
    signal output o;
    B() b;
    b.y <== a;
    o <== a;
}
component main = T();
