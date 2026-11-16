pragma circom 2.2.3;
template T() {
    signal input x;
    signal s <== B()(x);
}
component main = T();
