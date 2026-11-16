pragma circom 2.2.0;
template T() {
    signal input x;
    signal output {t} y;
    signal z;
    y.t = x;
    if (x == 2) { z <== x; }
    y <== x;
}
component main = T();
