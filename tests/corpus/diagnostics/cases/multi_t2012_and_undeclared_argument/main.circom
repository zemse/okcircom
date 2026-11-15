pragma circom 2.2.3;
template V(k, l) {
    signal input x;
}
template T() {
    signal input a;
    signal output o;
    component c = V(zz);
    component d = V(1, 2);
    var y = ww;
    o <== a;
}
component main = T();
