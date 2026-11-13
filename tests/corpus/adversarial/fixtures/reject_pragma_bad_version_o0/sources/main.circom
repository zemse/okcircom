pragma circom two;

template T() {
    signal input a;
    signal output o;
    o <== a * a;
}

component main = T();
