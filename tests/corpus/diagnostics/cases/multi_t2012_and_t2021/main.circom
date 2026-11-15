pragma circom 2.2.3;
template U(k) {
    signal input x;
    signal output y;
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    component c = U();
    var x = zz;
    o <== a;
}
component main = T();
