pragma circom 2.2.3;

// Signal and component rows read through an index unknown at constraint generation, stored whole into
// signals and variables, and as rows of inline arrays.
template Pair(k) {
    signal input x;
    signal output y[2];
    y[0] <== x * k;
    y[1] <== x + k;
}

template PartialSignals() {
    signal input i;
    signal input a;
    signal input s[2][2];
    signal output o[2][2];
    signal output p[2];
    signal output q[4];
    signal output r[1][2];
    var m[2][2] = [[1, 2], [3, 4]];
    o <-- [[7, 8], m[i]];
    component c[2];
    c[0] = Pair(3);
    c[1] = Pair(5);
    c[0].x <== a;
    c[1].x <== a;
    p <-- c[i].y;
    var v[2] = c[1 - i].y;
    q[0] <-- v[0];
    q[1] <-- v[1];
    var t[2][2] = [[1, 1], c[i].y];
    q[2] <-- t[1][0];
    q[3] <-- t[1][1] + t[0][0];
    r[i - 1] <-- s[i];
}

component main = PartialSignals();
