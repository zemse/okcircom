pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var m = 18446744069414584321;
    var x = 1 / m;
    c <== a * x;
}

component main = T();
