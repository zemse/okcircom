pragma circom 2.2.3;

// Calls of functions whose returns differ in length: a shorter return stored into a row chosen at run
// time and returned through recursion the reference only reaches at run time. No cell a shorter return
// leaves is read: circom's wasm copies the destination's length from the function's stack frame there,
// where its C++ keeps the destination's cells.
function pair(x) {
    if (x == 0) {
        return [3, 4];
    }
    return [1, 2, 5];
}

function walk(x, n) {
    if (x == 0) {
        return [3, 4];
    }
    if (n == 0) {
        return [1, 2, 5];
    }
    return walk(x - 1, n - 1);
}

template Uneven() {
    signal input a;
    signal input b;
    signal output o[3];
    var v[2][3];
    v[a] = pair(b - 2);
    var u[3] = walk(b, 4);
    o[0] <-- v[a][0] + v[a][1] * 10;
    o[1] <-- v[1 - a][0] + v[1 - a][2];
    o[2] <-- u[0] + u[1] * 10;
}

component main = Uneven();
