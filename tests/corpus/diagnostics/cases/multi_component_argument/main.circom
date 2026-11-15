pragma circom 2.2.3;
template U(k) {
    signal input x;
    signal output y;
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    component c = U(1);
    component d = U(c);
    d.x <== a;
    var p[2];
    var z = p;
    o <== a;
}
component main = T();
