pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a * n;
}
template T() {
    signal input x;
    var v = parallel x;
}
component main = T();
