pragma circom 2.2.3;

// Calls over stale cells (`r = m[i]`) in other shapes: an array result, an unknown branch, an unknown
// ternary arm, recursion, a template argument, a call made before the folded store, and a `log` in a call
// the reference runs at run time.
function double(x) { return x * 2; }
function pair(x) { var p[2]; p[0] = x; p[1] = x * 3; return p; }
function fact(x) { if (x <= 1) return 1; return x * fact(x - 1); }
function shout(x) { log(x); return x * 2; }

template Times(n) {
    signal input x;
    signal output y;
    y <== x * n;
}

template StaleCallShapes() {
    signal input i;
    signal output a[4];
    signal output b[2][2];
    signal output c[2];
    signal output d[2];
    signal output e[2];
    signal output f[2];
    signal output g[2];
    signal output h[2];
    var m[2][2] = [[1, 2], [3, 4]];
    var r[2] = [5, 6];
    component t[2];
    for (var k = 0; k < 2; k++) {
        r = m[i];
        var q[2] = pair(r[1]);
        a[2 * k] <-- q[0];
        a[2 * k + 1] <-- q[1];
        b[k] <-- pair(r[1]);
        var v = 7;
        if (i == 1) { v = double(r[1]); }
        c[k] <-- v;
        d[k] <-- i == 1 ? double(r[1]) : 3;
        e[k] <-- fact(r[1]);
        t[k] = Times(double(r[1]));
        t[k].x <== i;
        f[k] <== t[k].y;
        h[k] <-- shout(r[1]);
        r[1] = k + 2;
    }
    var s[2] = [5, 6];
    for (var k = 0; k < 2; k++) {
        g[k] <-- double(s[1]);
        s = m[i];
        s[1] = s[1] + 1;
    }
}

component main = StaleCallShapes();
