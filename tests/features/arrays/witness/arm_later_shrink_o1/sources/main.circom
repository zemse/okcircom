pragma circom 2.1.0;

// Arrays of components created later read whole in arms of inline switches with an unknown condition, their
// lengths from a template parameter, stored to variables of more cells: the reference's code copies the
// signal's length, so the variable's other cells keep their values.
template S(n) {
    signal input i;
    signal output q[n];
    q[0] <== i * i;
    for (var k = 1; k < n; k++) q[k] <== q[k - 1] + k;
}

template P(n) {
    signal input i;
    signal output q[n][2];
    for (var k = 0; k < n; k++) {
        q[k][0] <== i * k;
        q[k][1] <== q[k][0] + 1;
    }
}

bus B(n) {
    signal x[n];
    signal y;
}

template Q(n) {
    signal input i;
    output B(n) q;
    q.y <== i;
    for (var k = 0; k < n; k++) q.x[k] <== i * k;
}

template M() {
    signal input a;
    signal output o[4];
    component c;
    component d;
    component e;
    var v[3] = [7, 8, 9];
    v = a > 1 ? c.q : [1, 2, 3];
    var w[3][2] = a > 2 ? d.q : [[1, 2], [3, 4], [5, 6]];
    var u[3] = [4, 5, 6];
    u = a > 1 ? [1, 2, 3] : e.q.x;
    o[0] <-- v[0] + v[1] + v[2];
    o[1] <-- v[a - 1];
    o[2] <-- w[0][0] + w[1][1] + w[2][0];
    o[3] <-- u[0] + u[a - 1];
    c = S(2);
    c.i <== a;
    d = P(1);
    d.i <== a;
    e = Q(2);
    e.i <== a;
}

component main = M();
