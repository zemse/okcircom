pragma circom 2.2.3;

template IoPrivateOnly() {
    signal input a;
    signal input b;
    signal mid;
    signal output o;
    mid <== a * b;
    o <== mid * mid;
}

component main = IoPrivateOnly();
