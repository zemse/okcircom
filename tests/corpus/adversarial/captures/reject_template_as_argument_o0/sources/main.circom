pragma circom 2.2.3;

template A() {
    signal input x;
    signal output y;
    y <== x * x;
}

template B(n) {
    signal input x;
    signal output y;
    y <== x * n;
}

template T() {
    signal input a;
    signal output o;
    component c = B(A());
    c.x <== a;
    o <== c.y;
}

component main = T();
