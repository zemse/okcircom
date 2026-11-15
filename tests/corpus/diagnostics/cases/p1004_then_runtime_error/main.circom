template T() {
    signal input a;
    signal output o;
    o <== a * a * a;
}
component main = T();
