pragma circom 2.2.3;
function f(n) {
    var m = 2;
    var i = 0;
    while (i < 2) {
        m = m + 1;
        i++;
    }
    var x[m];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
