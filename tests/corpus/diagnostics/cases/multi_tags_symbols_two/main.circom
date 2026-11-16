pragma circom 2.2.0;
template T() {
    signal input x;
    signal output {t} y;
    z.t = 1;
    w.u = 2;
    y <== x;
}
component main = T();
