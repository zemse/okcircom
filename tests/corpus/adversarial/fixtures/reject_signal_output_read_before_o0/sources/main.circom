pragma circom 2.2.3;

template A() {
    signal input x;
    signal output y;
    y <== x * x;
}

template T() {
    signal input a;
    signal output o;
    component c = A();
    o <== c.y;
    c.x <== a;
}

component main = T();
