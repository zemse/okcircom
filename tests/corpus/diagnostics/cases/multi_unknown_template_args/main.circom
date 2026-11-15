pragma circom 2.2.3;
template U(k) {
    signal input x;
    signal output y;
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    component c = U(a);
    component d = U(a + 1);
    c.x <== a;
    d.x <== a;
    o <== a;
}
component main = T();
