pragma circom 2.2.3;

// Variable stores whose value is shorter or longer than the target (reference warnings, not errors):
// missing cells keep their previous value, extra cells are dropped, short inline rows are zero-padded.
template ArrayWeakStores() {
    signal input a;
    signal output o[4];
    var v[4];
    v = [1, 2];
    var w[2];
    w = [5, 6, 7];
    var m[2][3];
    m = [[1, 2], [3, 4, 5, 6]];
    m[0] = [7];
    var p[2][2] = [[1, 2], [3]];
    var q[3] = [9, 8];
    o[0] <== a * v[1] + v[3];
    o[1] <== a * w[1] + w[0];
    o[2] <== a * m[1][2] + m[0][0] + m[0][1] + m[0][2];
    o[3] <== a * p[1][1] + p[1][0] + q[2] + q[0];
}

component main = ArrayWeakStores();
