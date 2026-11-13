pragma circom 2.2.3;

// `log` corners: string escapes and punctuation, values next to strings, logs in recursion and
// in a run-time loop of a subcomponent, and logs that precede a failing assert.
function count(n) {
    log("count", n);
    if (n == 0) {
        return 0;
    }
    return 1 + count(n - 1);
}

template Inner() {
    signal input k;
    signal output r;
    var s = 1;
    for (var i = 0; i < k; i++) {
        s *= 2;
        log("inner step", i, "s =", s);
    }
    r <-- s;
}

template LogEdge() {
    signal input k;
    signal output r;
    signal output c;
    log("tab\there, backslash \\ and \n newline done");
    log("a,b;c", k, "", k);
    log(k * 0, -0, 1 - 2);
    component in = Inner();
    in.k <== k;
    r <== in.r;
    c <-- count(k);
    assert(k != 3);
    log("end");
}

component main = LogEdge();
