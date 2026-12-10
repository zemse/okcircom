pragma circom 2.1.0;

// Components read in arms of inline switches with an unknown condition before `c = T()` creates them:
// the reference creates each component at its declaration, so the arm reads its current values.
template S() {
    signal input i;
    signal output q;
    q <== i * i + 1;
}

template T(n) {
    signal input i;
    signal output q[n];
    for (var k = 0; k < n; k++) q[k] <== i * k + 1;
}

function f(x) {
    return x * 3;
}

template M() {
    signal input a;
    signal output o[8];
    component c;
    component d[2];
    component e[3];
    component g;
    component h[2];
    o[0] <-- a > 1 ? c.q : 0;
    o[1] <-- a > 1 ? d[1].q[2] : a;
    o[2] <-- a > 2 ? d[0].q[1] + 7 : d[1].q[0] + 5;
    for (var k = 0; k < 3; k++) {
        o[3 + k] <-- a > k ? e[k].q + k : 7;
        e[k] = S();
        e[k].i <== a + k;
    }
    o[6] <-- a > 1 ? f(g.q) + (a > 0 ? g.i : 4) : 0;
    o[7] <-- a > 0 ? h[a - 1].q : 9;
    c = S();
    c.i <== a;
    for (var k = 0; k < 2; k++) {
        d[k] = T(3 + k);
        d[k].i <== a + k;
    }
    g = S();
    g.i <== a + 1;
    h[0] = S();
    h[1] = S();
    h[0].i <== a;
    h[1].i <== 2 * a;
}

component main = M();
