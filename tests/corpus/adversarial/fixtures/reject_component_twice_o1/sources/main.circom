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
    c = A();
    c.x <== a;
    o <== c.y;
}

component main = T();
