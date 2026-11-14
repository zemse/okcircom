pragma circom 2.2.3;
bus P() { signal x; signal y; }
template T() {
    signal input i;
    signal input a;
    output P() o[2];
    o[i].x <== a;
}
component main = T();
