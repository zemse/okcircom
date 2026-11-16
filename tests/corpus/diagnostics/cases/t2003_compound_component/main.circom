pragma circom 2.2.3;
template T() {
    signal input x;
    component c;
    c += 1;
}
component main = T();
