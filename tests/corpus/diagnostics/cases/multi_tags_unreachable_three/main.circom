pragma circom 2.2.0;
template T() {
    signal input x;
    signal output {t} y;
    signal z;
    if (x == 1) {
        y.t = 1;
        y <== x;
        signal w;
    }
}
component main = T();
