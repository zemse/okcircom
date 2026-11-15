pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    for (var i = 0; i < 2; i++) {
        signal s;
    }
    var j = 0;
    while (j < 2) {
        signal t;
        j++;
    }
    o <== a;
}
component main = T();
