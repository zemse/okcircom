pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    if (1 == 1) {
        return 1;
    }
    return 2;
    o <== a;
}
component main = T();
