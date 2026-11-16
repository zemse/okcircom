pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a * n;
}
component main = parallel H(1);
