pragma circom 2.2.3;

// Function bodies over stale cells (`r = m[i]` with `i` unknown): a body's own reads and calls run at run
// time, and a call whose known value comes from such cells runs at run time unless every execution of it
// computed the same scalar; an array-valued call always does.
function double(x) { return x * 2; }
function calls(m, i) {
    var r[2] = [5, 6];
    var acc = 0;
    for (var k = 0; k < 2; k++) {
        r = m[i];
        acc = acc * 100 + double(r[1]);
        r[1] = k;
    }
    return acc + i * 100000;
}
function reads(m, i, n) {
    var r[2] = [5, 6];
    var acc = 0;
    var k = 0;
    while (k < n) {
        acc = acc * 10 + r[1];
        r = m[i];
        r[1] = r[1] + 1;
        k++;
    }
    return acc;
}
function once(m, i) {
    var r[2] = [5, 6];
    var acc = 0;
    for (var k = 0; k < 2; k++) {
        acc = acc * 10 + r[1];
        r = m[i];
        r[1] = r[1] + 1;
    }
    return acc;
}
function shifted(m, i, k) { var r[2] = [5, 6]; r = m[i]; return r[1] + k; }
function flat(m, i, k) { var r[2] = [5, 6]; r = m[i]; return r[1] + k * 0; }
function row(m, i) { var r[2] = [5, 6]; r = m[i]; var p[2]; p[0] = r[1]; p[1] = r[1] * 2; return p; }

template StaleCallBodies() {
    signal input i;
    signal input n;
    signal output a;
    signal output b;
    signal output c;
    signal output d[2];
    signal output e[2];
    signal output f[2];
    signal output g[2];
    var m[2][2] = [[1, 2], [3, 4]];
    a <-- calls(m, i);
    b <-- reads(m, i, n);
    c <-- once(m, i);
    for (var k = 0; k < 2; k++) {
        d[k] <-- shifted(m, i, k);
        e[k] <-- flat(m, i, k);
    }
    f <-- row(m, i);
    var q[2] = row(m, i);
    g[0] <-- q[0];
    g[1] <-- q[1];
}

component main = StaleCallBodies();
