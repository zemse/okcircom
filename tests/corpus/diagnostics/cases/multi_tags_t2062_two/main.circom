pragma circom 2.2.0;
template T() {
    signal input x;
    signal output {t, u} y;
    y.t = x;
    y.u = x;
    y <== x;
}
component main = T();
