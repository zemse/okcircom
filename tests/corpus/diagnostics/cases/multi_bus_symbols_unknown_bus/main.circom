pragma circom 2.2.0;
bus B() {
    C() c;
    signal a[z];
}
template T() {
    signal input x;
    D() d;
}
component main = T();
