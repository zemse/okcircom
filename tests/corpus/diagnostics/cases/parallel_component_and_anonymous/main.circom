pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a * n;
}
template T() {
    signal input x;
    signal output o;
    component c = parallel H(2);
    c.a <== x;
    o <== parallel H(3)(c.b);
}
component main = T();
