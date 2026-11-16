pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a;
}
component main = parallel H();
