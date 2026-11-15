pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var v[3];
    v[18446744069414584321] = 1;
    c <== a * v[0];
}

component main = T();
