pragma circom 2.2.3;
template H(n) {
    signal input a;
    signal output b;
    b <== a;
}
component main {public [a]} = parallel H(1, 2);
