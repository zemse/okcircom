pragma circom 2.2.3;
function f(n) {
    var i = 0;
    while (i < n) {
        var x[i + 1];
        i++;
    }
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
