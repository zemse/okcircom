pragma circom 2.1.0;

// Function bodies run at witness time holding an inline switch with an unknown condition over arrays:
// call arms, an inline switch nested in an arm, a whole array returned and passed on.
function g(k) {
    var r[3] = [1, 2, 3];
    return [r[k], k, 2];
}

function weighted(a) {
    var w[3] = a > 1 ? g(2) : (a > 0 ? [7, 8, 9] : g(0));
    var s = 0;
    for (var i = 0; i < 3; i++) {
        s += w[i] * (i + 1);
    }
    return s;
}

function summed(a) {
    var w[3] = a > 1 ? g(2) : (a > 0 ? [7, 8, 9] : [4, 5, 6]);
    return w[0] + w[1] + w[2];
}

function indexed(a) {
    var w[3];
    w = a > 1 ? g(2) : [4, 5, 6];
    return w[a] + w[2];
}

function chosen(x) {
    return x > 1 ? g(1) : [4, 5, 6];
}

template S() {
    signal input i;
    signal output q;
    q <== i + 1;
}

template Main() {
    signal input a[3];
    signal output o[5][3];
    signal p[3];
    component c[3];
    for (var i = 0; i < 3; i++) {
        c[i] = S();
        p[i] <-- a[i] > 2 ? c[i].q * 2 : weighted(a[i]);
        c[i].i <== a[i];
        o[0][i] <== p[i] * a[i];
        o[1][i] <-- weighted(a[i]);
        o[2][i] <-- summed(a[i]);
        o[3][i] <-- indexed(a[i]);
        var v[3] = chosen(a[i]);
        o[4][i] <-- v[2] + v[0] * 10;
    }
}

component main = Main();
