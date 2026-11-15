pragma circom 2.2.3;
function f(n) {
    var x[n];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    var p[2];
    var y = p + f(1);
    o <== a;
}
component main = T();
