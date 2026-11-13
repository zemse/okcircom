pragma circom 2.2.3;

// circomlib BinSum with a function-computed output width, and MultiAND by template recursion over
// component arrays, mixed with tuples and an anonymous component per loop pass.

function nbits(a) {
    var n = 1;
    var r = 0;
    while (n - 1 < a) {
        r++;
        n *= 2;
    }
    return r;
}

template BinSum(n, ops) {
    var nout = nbits((2 ** n - 1) * ops);
    signal input in[ops][n];
    signal output out[nout];
    var lin = 0;
    var lout = 0;
    var k;
    var j;
    var e2;
    e2 = 1;
    for (k = 0; k < n; k++) {
        for (j = 0; j < ops; j++) {
            lin += in[j][k] * e2;
        }
        e2 = e2 + e2;
    }
    e2 = 1;
    for (k = 0; k < nout; k++) {
        out[k] <-- (lin >> k) & 1;
        out[k] * (out[k] - 1) === 0;
        lout += out[k] * e2;
        e2 = e2 + e2;
    }
    lin === lout;
}

template AND() {
    signal input a;
    signal input b;
    signal output out;
    out <== a * b;
}

template MultiAND(n) {
    signal input in[n];
    signal output out;
    component and1;
    component and2;
    component ands[2];
    if (n == 1) {
        out <== in[0];
    } else if (n == 2) {
        and1 = AND();
        and1.a <== in[0];
        and1.b <== in[1];
        out <== and1.out;
    } else {
        and2 = AND();
        var n1 = n \ 2;
        var n2 = n - n \ 2;
        ands[0] = MultiAND(n1);
        ands[1] = MultiAND(n2);
        var i;
        for (i = 0; i < n1; i++) ands[0].in[i] <== in[i];
        for (i = 0; i < n2; i++) ands[1].in[i] <== in[n1 + i];
        and2.a <== ands[0].out;
        and2.b <== ands[1].out;
        out <== and2.out;
    }
}

template T(n) {
    signal input x[3][n];
    signal input flags[5];
    signal output sum[nbits((2 ** n - 1) * 3)];
    signal output all;
    signal output pairs[2];
    component adder = BinSum(n, 3);
    for (var i = 0; i < 3; i++) {
        for (var b = 0; b < n; b++) {
            adder.in[i][b] <== x[i][b];
        }
    }
    sum <== adder.out;
    all <== MultiAND(5)(flags);
    for (var i = 0; i < 2; i++) {
        pairs[i] <== AND()(flags[2 * i], flags[2 * i + 1]);
    }
}

component main = T(4);
