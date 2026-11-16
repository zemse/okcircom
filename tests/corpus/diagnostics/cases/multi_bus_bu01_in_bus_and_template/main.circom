pragma circom 2.2.0;
bus B(n) {
    signal a[n];
}
bus C() {
    B() b;
}
template T() {
    signal input x;
    B(1, 2) q;
}
component main = T();
