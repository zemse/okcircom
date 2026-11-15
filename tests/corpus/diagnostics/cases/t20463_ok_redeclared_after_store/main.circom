pragma circom 2.2.3;
function f(n) {
    var m = 1;
    {
        m = 2;
        var m = 3;
        var x[m];
    }
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
