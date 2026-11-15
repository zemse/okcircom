pragma circom 2.2.3;
template U(k, l) {
    signal input x;
    signal output y;
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    component c = U(1, 1);
    component d = U(c, c);
    o <== a;
}
component main = T();
