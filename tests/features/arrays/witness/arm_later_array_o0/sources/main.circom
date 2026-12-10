pragma circom 2.1.0;

// Arrays of components created later read whole in arms of inline switches with an unknown condition: the
// lengths come from the member's declaration, else from the store's target or the other arm.
template S() {
    signal input i;
    signal output q[2];
    q[0] <== i * i;
    q[1] <== q[0] + 1;
}

template T(n) {
    signal input i;
    signal output q[n];
    q[0] <== i * i + 2;
    for (var k = 1; k < n; k++) q[k] <== q[k - 1] + k;
}

template U() {
    signal input i[2];
    signal output q[2][2];
    q[0][0] <== i[0] * i[1];
    q[0][1] <== i[0] + 1;
    q[1][0] <== i[1] + 2;
    q[1][1] <== i[0] * 3;
}

template M() {
    signal input a;
    signal output o[3];
    signal output p[3];
    signal output r;
    component c;
    component d;
    component e[2];
    component g;
    var w[2] = [7, 8];
    o <-- a > 1 ? d.q : [1, 2, 3];
    var v[2] = a > 1 ? c.q : w;
    var x[2];
    x = a > 2 ? [3, 4] : c.q;
    var y[2] = a > 1 ? (a > 2 ? e[1].q : [5, 6]) : [1, 2];
    var z[2][2] = a > 0 ? g.q : [[1, 2], [3, 4]];
    var s[2] = a > 1 ? g.q[1] : g.i;
    var t[2];
    for (var k = 0; k < 2; k++) {
        t[k] = a > k ? c.q[k] : k;
    }
    p <-- a > 1 ? [v[0] + v[1], x[0] * x[1], y[0] + y[1]] : [z[0][1], z[1][0], s[0] + s[1]];
    r <-- t[0] + t[1] + z[1][1] + s[1];
    c = S();
    c.i <== a;
    d = T(3);
    d.i <== a + 1;
    for (var k = 0; k < 2; k++) {
        e[k] = T(2);
        e[k].i <== a + k;
    }
    g = U();
    g.i[0] <== a;
    g.i[1] <== a + 5;
}

component main = M();
