pragma circom 2.2.3;

// Functions over arrays of run-time values: array parameters, array results, `return` of an array
// from inside a loop under a run-time condition, and run-time indexes into variable arrays.
function sorted3(v) {
    var r[3] = v;
    for (var i = 0; i < 3; i++) {
        for (var j = 0; j + 1 < 3 - i; j++) {
            if (r[j] > r[j + 1]) {
                var t = r[j];
                r[j] = r[j + 1];
                r[j + 1] = t;
            }
        }
    }
    return r;
}

function prefix(v, n) {
    var r[3];
    var s = 0;
    for (var i = 0; i < 3; i++) {
        s += v[i];
        r[i] = s;
        if (s > n) {
            return r;
        }
    }
    return r;
}

function pick(v, i) {
    return v[i];
}

template ArraysInFunctions() {
    signal input x[3];
    signal input n;
    signal output s[3];
    signal output p[3];
    signal output q;
    var r[3] = sorted3(x);
    for (var i = 0; i < 3; i++) {
        s[i] <-- r[i];
    }
    var pr[3] = prefix(x, n);
    for (var i = 0; i < 3; i++) {
        p[i] <-- pr[i];
    }
    q <-- pick(x, 1) + pick(r, 2);
}

component main = ArraysInFunctions();
