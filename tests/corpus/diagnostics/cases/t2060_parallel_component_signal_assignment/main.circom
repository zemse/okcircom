pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a * n;
}
template T() {
    signal input x;
    signal output o;
    component c = H(1);
    o <== parallel c;
}
component main = T();
