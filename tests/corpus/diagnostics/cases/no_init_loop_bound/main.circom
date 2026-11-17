pragma circom 2.2.3;
template T() {
    signal input a;
    signal output c;
    var n;
    var s = 0;
    for (var i = 0; i < n; i++) s = s + i;
    c <== a * s;
}
component main = T();
