pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    signal d;
    d <-- a * a;
    c <== a * 18446744069414584321 + d;
}

component main = T();
