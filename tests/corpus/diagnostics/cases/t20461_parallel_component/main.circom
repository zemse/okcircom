pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    component c = parallel H(x);
    c.a <== x;
}
component main = T();
