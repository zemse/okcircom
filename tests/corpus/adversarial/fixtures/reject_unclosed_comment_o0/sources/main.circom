pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    o <== a * a;
}
/* never closed
component main = T();
