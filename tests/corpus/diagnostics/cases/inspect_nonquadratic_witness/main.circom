pragma circom 2.2.3;
template T() {
    signal input a;
    signal input b;
    signal output o;
    signal t;
    t <-- a / b;
    o <== a * b + t;
}
component main = T();
