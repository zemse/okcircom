pragma circom 2.2.0;
bus B() {
    signal a;
}
bus C() {
    signal c;
}
template T() {
    signal input x;
    B() p;
    C() q;
    signal s;
    p <== q;
    s <== p;
    p <== s;
}
component main = T();
