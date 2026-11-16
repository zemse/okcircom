pragma circom 2.2.3;
template T() {
    signal input x;
    var a = 1;
    a /= 0;
}
component main = T();
