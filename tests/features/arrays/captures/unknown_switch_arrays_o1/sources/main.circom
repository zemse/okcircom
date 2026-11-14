pragma circom 2.2.3;

// Inline switches over arrays with a condition unknown at constraint generation, as values of variables,
// signals, inline array rows and function results, and nested.
function pick(c, a, b) {
    return c ? a : b;
}

template SwitchArrays() {
    signal input i;
    signal input j;
    signal output o[2];
    signal output p[2][2];
    signal output q[8];
    var a[2] = [1, 2];
    var b[2] = [3, 4];
    var c[2] = [5, 6];
    o <-- i == 0 ? a : b;
    p[1] <-- i == 0 ? a : b;
    p[0] <-- [5, 6];
    var t[2][2] = [[7, 8], j == 0 ? a : c];
    q[0] <-- t[1][0];
    q[1] <-- t[1][1];
    var r[2] = pick(i, a, b);
    q[2] <-- r[0];
    q[3] <-- r[1];
    var n[2] = i == 0 ? a : (j == 0 ? b : c);
    q[4] <-- n[0];
    q[5] <-- n[1];
    var s = 0;
    for (var k = 0; k < 2; k++) {
        var u[2] = k == i ? a : b;
        s = s + u[0] * 10 + u[1];
    }
    q[6] <-- s;
    q[7] <-- i * j;
}

component main = SwitchArrays();
