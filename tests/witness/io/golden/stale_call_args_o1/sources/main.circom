pragma circom 2.2.3;

// Calls whose arguments read cells a folded store (`r = m[i]`) leaves stale: the reference runs a call at
// run time, with the run-time arguments, unless every execution of it computed the same value.
function double(x) { return x * 2; }
function inc(x) { return x + 1; }
function sum(a) { return a[0] + a[1]; }
function f(x, y) { return x * 10 + y; }

template StaleCallArgs() {
    signal input i;
    signal output a[2];
    signal output b[2];
    signal output c[2];
    signal output d[2];
    signal output e[2];
    signal output g[2];
    var m[2][2] = [[1, 2], [3, 4]];
    var r[2] = [5, 6];
    for (var k = 0; k < 2; k++) {
        r = m[i];
        a[k] <-- double(r[1]);
        b[k] <-- double(inc(r[1]));
        c[k] <-- double(r[1] + 1);
        d[k] <-- f(r[1], i);
        e[k] <-- sum(r);
        r[1] = k;
    }
    var s[2] = [5, 6];
    for (var k = 0; k < 2; k++) {
        s = m[i];
        g[k] <-- double(s[1]);
    }
}

component main = StaleCallArgs();
