pragma circom 2.2.3;

// Array forms the witness alone resolves, mixed with loops and functions: inline switches over arrays with
// an unknown condition, partial reads and stores through unknown indexes, functions returning inline
// arrays used as template arguments, unknown indexes inside function loops, and an uninitialized variable.

function coefficients(k) {
    return [k, k + 1, k * k];
}

function rotate(arr, n, shift) {
    var out[3];
    for (var k = 0; k < n; k++) {
        out[k] = arr[(k + shift) % n];
    }
    return out;
}

function put(i, v) {
    var arr[3];
    arr[i] = v;
    return arr;
}

template Weighted(w) {
    signal input in[3];
    signal output out;
    var acc = 0;
    for (var i = 0; i < 3; i++) {
        acc += w[i] * in[i];
    }
    out <== acc;
}

template T() {
    signal input c;
    signal input i;
    signal input a;
    signal input m[2][3];
    signal output first[2];
    signal output known;
    signal output row[3];
    signal output rotated[3];
    signal output placed[3];
    signal output weighted;
    signal output zero;
    var pick[2] = c == 0 ? [1, 2] : [3, 4];
    first[0] <-- pick[0];
    first[1] <-- pick[1];
    known <== pick[1] * a;
    var r[3];
    r = m[i];
    var grid[2][3];
    grid[i] = r;
    grid[1 - i] = [7];
    for (var k = 0; k < 3; k++) {
        row[k] <-- r[k] + grid[0][k];
    }
    rotated <-- rotate(m[0], 3, i);
    placed <-- put(i, a);
    weighted <== Weighted(coefficients(2))(m[1]);
    var x;
    zero <== a * x + weighted;
}

component main = T();
