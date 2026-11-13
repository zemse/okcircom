pragma circom 2.2.3;

template A() {
    signal input x;
    signal output y;
    y <== x * x;
}

template T() {
    signal input a;
    signal output o;
    component c[2];
    c[0] = A();
    c[0].x <== a;
    o <== c[0].y;
}

component main = T();
