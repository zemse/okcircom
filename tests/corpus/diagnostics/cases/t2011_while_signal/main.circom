pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var i = 0;
    while (i < 1) {
        signal s;
        i++;
    }
    o <== a * a;
}
component main = T();
