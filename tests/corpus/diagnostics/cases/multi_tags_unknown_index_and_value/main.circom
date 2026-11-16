pragma circom 2.2.0;
template T() {
    signal input x;
    signal output {t} y[2];
    var i = 0;
    if (x == 0) { i = 1; }
    y[i].t = x;
    y[0] <== x;
    y[1] <== x;
}
component main = T();
