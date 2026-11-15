pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    if (a == 1) {
        signal s;
    }
    o <== a;
}
component main = T();
