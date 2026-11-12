pragma circom 2.2.3;

// Reads through indexes unknown at constraint generation: each yields one unconstrained value, so only
// witness assignments use them.
template Pair() {
    signal input x[2];
    signal output y;
    y <== x[0] * x[1];
}

template Square() {
    signal input x;
    signal output y;
    y <== x * x;
}

template UnknownIndexReads() {
    signal input i;
    signal input in[3];
    signal input m[2][2];
    signal output o[5];
    var v[3] = [1, 2, 3];
    var u = v[i];
    component c = Pair();
    c.x <== [in[0], in[1]];
    component p[2];
    p[0] = Square();
    p[1] = Square();
    p[0].x <== in[2];
    p[1].x <== in[0];
    o[0] <-- in[i];
    o[1] <-- m[i][1] + u;
    o[2] <-- c.x[i];
    o[3] <-- p[i].y;
    o[4] <-- v[i] * 2;
    o[0] * o[1] === o[2] + o[3] + o[4];
}

component main = UnknownIndexReads();
