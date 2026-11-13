pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    a + 1;
    o <== a * a;
}

component main = T();
