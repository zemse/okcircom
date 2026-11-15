pragma circom 2.2.3;
template A() {
    signal input a;
}
template T() {
    signal input a;
    signal output o;
    var x[2] = [1, 2];
    var y = 1 == 1 ? x : 3;
    o <== a * a;
}
component main = T();
