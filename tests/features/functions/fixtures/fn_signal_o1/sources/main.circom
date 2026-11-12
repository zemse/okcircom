pragma circom 2.2.3;

// Functions over signal expressions: linear and quadratic results become constraints, an array
// result fills a signal array and a nested call passes symbolic values through.
function lin(x, y) {
    var t = 2 * x;
    t += y;
    return t + 1;
}

function quad(x, y) {
    var z = x * y;
    return z - lin(3, 4);
}

function spread(x) {
    var r[3];
    for (var i = 0; i < 3; i++) {
        r[i] = x * (i + 1);
    }
    return r;
}

function twice(v) {
    return lin(v, v) - 1;
}

template FnSignal() {
    signal input a;
    signal input b;
    signal output o;
    signal output q;
    signal output r[3];
    signal output t;
    o <== lin(a, b);
    q <== quad(a, b);
    r <== spread(a + b);
    t <== twice(quad(a, 2)) * b;
}

component main = FnSignal();
