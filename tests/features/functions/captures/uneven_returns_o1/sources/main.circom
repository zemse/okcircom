pragma circom 2.2.3;

// Functions whose returns differ in length: the witness function takes the cells of its caller's
// destination as extra parameters, which a shorter return ends with, stored into a row chosen at run
// time, into a whole variable, and through recursion the reference only reaches at run time.
function pair(x) {
    if (x != 0) {
        return [1, 2, 5];
    }
    return [3, 4];
}

function walk(x, n) {
    if (x != 0) {
        return [x, n, 5];
    }
    if (n == 0) {
        return [3, 4];
    }
    return walk(x, n - 1);
}

template Uneven() {
    signal input a;
    signal input b;
    signal output o[3];
    signal output p[3];
    signal output q;
    var v[2][3];
    v[0][2] = 7;
    v[1][2] = 9;
    v[a] = pair(b);
    var w[3];
    w[2] = 11;
    w = pair(a + b);
    var u[3] = walk(b, 2);
    for (var i = 0; i < 3; i++) {
        o[i] <-- v[0][i] + v[1][i] * 10;
        p[i] <-- w[i] + u[i] * 100;
    }
    q <== o[0] * p[0];
}

component main = Uneven();
