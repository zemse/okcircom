pragma circom 2.2.3;
template A(n) {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    signal y <== A(_)(x);
}
component main = T();
