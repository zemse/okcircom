pragma circom 2.2.0;
bus B() {
    signal a;
    signal b[a];
    signal c[a];
}
template T() {
    signal input x;
    B() bb;
    signal y[x];
}
component main = T();
