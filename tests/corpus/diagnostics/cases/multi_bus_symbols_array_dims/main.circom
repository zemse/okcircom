pragma circom 2.2.0;
bus B(n) {
    signal {t} a[n];
}
bus C() {
    B(q) {a} b[m][p];
}
template T() {
    signal input x;
    B(r) {a, t} y[k];
    B(1) {a} z;
}
component main = T();
