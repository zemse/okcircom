pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    signal t;
    var i = 0;
    while (i < a) {
        t <== a;
        i++;
    }
    o <== a;
}
component main = T();
