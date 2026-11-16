pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a * n;
}
template T() {
    signal input x;
    component c = parallel H(1);
    component d;
    d = parallel c;
}
component main = T();
