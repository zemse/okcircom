pragma circom 2.2.0;
template T() {
    signal input x;
    signal output {t} y;
    var i = 0;
    while (i < x) {
        y.t = 1;
        i += 1;
    }
    y <== x;
}
component main = T();
