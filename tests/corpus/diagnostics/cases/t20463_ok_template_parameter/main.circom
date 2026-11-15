pragma circom 2.2.3;
template T(n) {
    var x[n];
    signal input a;
    signal output o;
    o <== a;
}
component main = T(2);
