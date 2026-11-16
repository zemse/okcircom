pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    signal output o;
    o <== parallel H(1, 2)(x);
}
component main = T();
