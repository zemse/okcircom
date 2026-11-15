pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    signal t;
    if (a > 0) {
        signal s;
        t <== a;
    }
    o <== a;
}
component main = T();
