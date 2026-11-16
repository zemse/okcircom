pragma circom 2.2.0;
bus B(n) {
    signal a;
    signal b[a];
}
bus C() {
    signal c;
    c === 1;
}
template T() {
    signal input x;
}
component main = T();
