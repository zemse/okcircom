pragma circom 2.2.3;

// Functions over their own stale cells (`r = m[i]` with `i` unknown leaves `r[1]` known as 6 while the
// witness holds `m[i][1]`), called where the value varies: the reference runs them at run time, so their
// branches, loop bounds and returns follow the run-time cells. A call computing one value each time
// keeps that constant.
function branch(m, i, k) { var r[2] = [5, 6]; r = m[i]; if (r[1] == 6) { return 10 + k; } else { return 20 + k; } }
function bound(m, i, k) { var r[2] = [5, 6]; r = m[i]; var acc = k; for (var j = 0; j < r[1]; j++) { acc += 1; } return acc; }
function nested(m, i, k) { return branch(m, i, k) + 100; }
function early(m, i, k) { var r[2] = [5, 6]; r = m[i]; if (r[1] == 6) return k; return k + 50; }
function counted(m, i, k) { var r[2] = [5, 6]; r = m[i]; var j = 0; while (j < r[1]) { j++; } return j + k; }
function picked(m, i, k) { var r[2] = [5, 6]; r = m[i]; var p[3] = [k, k + 1, k + 2]; return p[r[1] - 4]; }

template StaleCallBranches() {
    signal input i;
    signal output a[2];
    signal output b;
    signal output c[2];
    signal output d[2];
    signal output e[2];
    signal output f[2];
    signal output g[2];
    var m[2][2] = [[1, 2], [3, 4]];
    for (var k = 0; k < 2; k++) {
        a[k] <-- branch(m, i, k);
        c[k] <-- bound(m, i, k);
        d[k] <-- nested(m, i, k);
        e[k] <-- early(m, i, k);
        f[k] <-- counted(m, i, k);
    }
    b <-- branch(m, i, 0);
    for (var k = 0; k < 2; k++) {
        g[k] <-- picked(m, i, k) * (k + 1);
    }
}

component main = StaleCallBranches();
