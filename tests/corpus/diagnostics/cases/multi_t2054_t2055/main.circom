pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    signal s;
    var v;
    s = 1;
    v <== 1;
    o <== a;
}
component main = T();
