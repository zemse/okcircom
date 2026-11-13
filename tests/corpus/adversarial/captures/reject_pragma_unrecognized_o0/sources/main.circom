pragma circom 2.2.3;
pragma foo;

template T() {
    signal input a;
    signal output o;
    o <== a * a;
}

component main = T();
