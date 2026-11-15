pragma circom 2.2.3;
template T(n) {
    signal input a;
    signal output o;
    var x[n];
    var y = n;
    o <== a;
}
component main = T([1, 2]);
