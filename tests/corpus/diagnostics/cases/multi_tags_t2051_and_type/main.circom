pragma circom 2.2.0;
template T() {
    signal input {t} x;
    var v[2];
    v = x;
}
component main = T();
