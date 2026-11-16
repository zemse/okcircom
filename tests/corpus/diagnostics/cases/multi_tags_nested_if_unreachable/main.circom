pragma circom 2.2.0;
template T() {
    signal input x;
    signal output {t} y;
    if (x == 1) {
        if (x == 2) {
            y.t = x;
        }
    }
    y <== x;
}
component main = T();
