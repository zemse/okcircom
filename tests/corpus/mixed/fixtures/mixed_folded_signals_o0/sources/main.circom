pragma circom 2.2.3;

// Signal arrays assigned with `<--` from forms the reference folds to one NonQuadratic cell: an inline
// switch over arrays with an unknown condition and a row read through an unknown index, in a loop over
// rows of a table built by a function, then constrained cell by cell.

function table(n) {
    var t[4][2];
    for (var i = 0; i < n; i++) {
        t[i] = [i, i * i];
    }
    return t;
}

template T(n) {
    signal input sel[n];
    signal input a;
    signal output picked[n][2];
    signal output rows[n][2];
    signal output prod[n];
    var t[4][2] = table(4);
    for (var i = 0; i < n; i++) {
        picked[i] <-- sel[i] == 0 ? [a, 1] : t[i];
        rows[i] <-- t[sel[i]];
        prod[i] <== picked[i][0] * rows[i][1] + a;
    }
}

component main = T(3);
