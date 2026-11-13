pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var arr[3] = [1, 2, 3];
    var k = 0;
    if (a == 2) { k = 1; }
    signal s[arr[k]];
    o <== a;
}

component main = T();
