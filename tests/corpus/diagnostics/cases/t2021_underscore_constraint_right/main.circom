pragma circom 2.2.3;
template T() {
    signal input x;
    x === _;
}
component main = T();
