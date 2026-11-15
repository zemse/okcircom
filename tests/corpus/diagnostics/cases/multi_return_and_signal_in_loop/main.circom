pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    for (var i = 0; i < 2; i++) {
        signal s;
    }
    return 1;
    o <== a;
}
component main = T();
