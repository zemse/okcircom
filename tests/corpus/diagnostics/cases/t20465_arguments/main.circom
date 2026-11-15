pragma circom 2.2.3;
template A(n) {
    signal input a;
}
template T() {
    signal input a;
    signal output o;
    o <== A(1, 2)(a);
}
component main = T();
