pragma circom 2.2.3;
function f(n) {
    for (var i = 0; i < 2; i++) {
        var k = 3;
        var x[k];
    }
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
