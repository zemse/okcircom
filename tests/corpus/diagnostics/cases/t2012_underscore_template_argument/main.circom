pragma circom 2.2.3;
template T() {
    signal input x;
    component c = T(_);
}
component main = T();
