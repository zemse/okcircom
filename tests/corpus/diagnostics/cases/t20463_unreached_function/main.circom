pragma circom 2.2.3;
function g(n) {
    var x[n];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a;
}
component main = T();
