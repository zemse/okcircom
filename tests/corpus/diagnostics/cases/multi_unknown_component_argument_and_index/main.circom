pragma circom 2.2.3;
template V(k) {
    signal input x;
}
template T() {
    signal input a;
    signal output o;
    component c[2];
    var i = 0;
    if (a > 0) {
        i = 1;
    }
    c[a] = V(a);
    o <== a;
}
component main = T();
