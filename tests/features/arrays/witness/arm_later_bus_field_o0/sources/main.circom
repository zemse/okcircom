pragma circom 2.1.0;

// Bus fields of components created later read in arms of inline switches with an unknown condition, single
// fields and whole field arrays, whose lengths come from the bus declaration, else from the store's target.
bus B() {
    signal x;
    signal y[2];
}

bus C(n) {
    signal x;
    signal y[n];
}

template S() {
    signal input i;
    output B q;
    q.x <== i * i;
    q.y[0] <== i;
    q.y[1] <== i + 1;
}

template T() {
    signal input i;
    output C(3) q[2];
    for (var k = 0; k < 2; k++) {
        q[k].x <== i * k + 1;
        q[k].y[0] <== i + k;
        q[k].y[1] <== i * i + k;
        q[k].y[2] <== i + 2 * k;
    }
}

template M() {
    signal input a;
    signal output o[4];
    signal output p[2];
    signal output r[3];
    component c;
    component d[2];
    component e;
    o[0] <-- a > 1 ? c.q.y[1] : 5;
    o[1] <-- a > 1 ? c.q.y[0] + c.q.x : 6;
    o[2] <-- a > 0 ? d[1].q.y[1] : 7;
    o[3] <-- a > 2 ? e.q[1].y[2] + e.q[0].x : 8;
    p <-- a > 1 ? c.q.y : [1, 2];
    var v[2] = a > 1 ? d[0].q.y : [3, 4];
    r <-- a > 0 ? e.q[0].y : [v[0], v[1], 9];
    c = S();
    c.i <== a;
    for (var k = 0; k < 2; k++) {
        d[k] = S();
        d[k].i <== a + k;
    }
    e = T();
    e.i <== a + 3;
}

component main = M();
