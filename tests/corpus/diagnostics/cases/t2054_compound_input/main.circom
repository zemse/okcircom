pragma circom 2.2.3;
template T() {
    signal input x;
    x *= 2;
}
component main = T();
