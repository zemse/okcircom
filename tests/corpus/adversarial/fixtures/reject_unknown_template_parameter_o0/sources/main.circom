pragma circom 2.2.3;

template A(n) {
    signal input x;
    signal output y;
    y <== x * n;
}

template T() {
    signal input a;
    signal output o;
    var k = 0;
    if (a == 1) {
        k = 1;
    }
    component c = A(k);
    c.x <== a;
    o <== c.y;
}

component main = T();
