pragma circom 2.2.3;
template T() {
    signal input a;
    signal output c;
    var x;
    if (x == 0) { c <== a * 2; } else { c <== a * 3; }
}
component main = T();
