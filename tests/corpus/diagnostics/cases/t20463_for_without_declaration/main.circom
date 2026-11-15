pragma circom 2.2.3;
function f(n) {
    var i;
    for (i = 0; i < 2; i++) {
    }
    var x[i];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
