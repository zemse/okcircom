pragma circom 2.2.3;

template Z() {
    signal input a;
    signal input b;
    signal output o;
    signal output p;
    signal x;
    signal y;
    x <== a;
    y <== a;
    o <== a * b + x - y;
    p <== x - y + b;
}

component main = Z();
