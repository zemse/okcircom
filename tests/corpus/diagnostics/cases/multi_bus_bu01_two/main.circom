pragma circom 2.2.0;
bus B(n) {
    signal a[n];
}
template T() {
    signal input x;
    B() p;
    B(1, 2) q;
}
component main = T();
