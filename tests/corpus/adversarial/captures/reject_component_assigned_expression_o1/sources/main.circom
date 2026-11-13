pragma circom 2.2.3;

template A() {
    signal input x;
    signal output y;
    y <== x * x;
}

template T() {
    signal input a;
    signal output o;
    component c;
    c = 3;
    o <== a;
}

component main = T();
