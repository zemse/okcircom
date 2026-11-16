pragma circom 2.2.0;
template T() {
    signal input x;
    signal output {t} y;
    var a = y.u;
    var b = x.t;
    y <== x;
}
component main = T();
