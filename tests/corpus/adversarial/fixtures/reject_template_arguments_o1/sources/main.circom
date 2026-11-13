pragma circom 2.2.3;

template A(n) {
    signal input x;
    signal output y;
    y <== x * n;
}

template T() {
    signal input a;
    signal output o;
    component c = A(1, 2);
    c.x <== a;
    o <== c.y;
}

component main = T();
