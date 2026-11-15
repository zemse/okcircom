pragma circom 2.2.3;
function f(n) {
    if (n > 0) {
        var x[n];
    } else {
        var y[n];
    }
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
