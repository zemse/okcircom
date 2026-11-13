pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    o <== a ** 2;
}

component main = T();
