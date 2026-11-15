pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    if (1 == 1) signal s;
    o <== a * a;
}
component main = T();
