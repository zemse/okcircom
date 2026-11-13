pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    o <== 2 / a;
}

component main = T();
