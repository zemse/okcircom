pragma circom 2.2.3;
template T() {
    signal input x;
    var a = x == 0 ? _ : 1;
}
component main = T();
