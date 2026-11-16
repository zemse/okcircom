pragma circom 2.2.0;
template T() {
    signal input {t} x;
    signal y[x];
}
component main = T();
