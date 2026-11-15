pragma circom 2.2.3;
function f(n) {
    return 1;
}
template T() {
    signal input a;
    signal output o;
    for (var i = 0; i < 2; i++) {
        signal s;
    }
    var x = zz;
    o <== a;
}
component main = T();
