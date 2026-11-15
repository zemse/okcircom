pragma circom 2.2.3;
function f(n) {
    signal s;
    if (n > 0) {
        return 1;
    }
}
template T() {
    signal input a;
    signal output o;
    var y = f(1);
    o <== a;
}
component main = T();
