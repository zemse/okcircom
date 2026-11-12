pragma circom 2.2.3;

// Functions over known values: recursion, a while loop, an array result and a call as an array
// length, a loop bound and a template parameter.
function fib(n) {
    if (n < 2) return n;
    return fib(n - 1) + fib(n - 2);
}

function nbits(a) {
    var n = 1;
    var r = 0;
    while (n - 1 < a) {
        r++;
        n *= 2;
    }
    return r;
}

function powers(base) {
    var r[3];
    r[0] = 1;
    for (var i = 1; i < 3; i++) r[i] = r[i - 1] * base;
    return r;
}

template Scale(k) {
    signal input in;
    signal output out;
    out <== in * k;
}

template FnKnown(n) {
    signal input a;
    signal output o[nbits(n)];
    signal output p;
    signal output q[3];
    for (var i = 0; i < nbits(n); i++) {
        o[i] <== a * fib(i + 3);
    }
    component s = Scale(fib(10) - nbits(n));
    s.in <== a;
    p <== s.out;
    var w[3] = powers(n);
    for (var i = 0; i < 3; i++) q[i] <== w[i] * a;
}

component main = FnKnown(37);
