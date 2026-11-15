template T() {
    signal input a;
    signal output o;
    o <== a * b;
}
component main = T();
