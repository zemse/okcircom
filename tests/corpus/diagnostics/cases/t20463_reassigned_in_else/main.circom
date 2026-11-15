pragma circom 2.2.3;
function f(n) {
    var m = 2;
    if (n > 0) {
        var x[m];
    } else {
        m = 5;
    }
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
