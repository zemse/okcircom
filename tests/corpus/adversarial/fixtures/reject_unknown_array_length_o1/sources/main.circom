pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var k = 1;
    if (a == 1) {
        k = 2;
    }
    signal s[k];
    o <== a;
}

component main = T();
