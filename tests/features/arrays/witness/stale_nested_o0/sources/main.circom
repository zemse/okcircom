pragma circom 2.2.3;

// Stale cells over two dimensions: a plane read through an unknown index, a nested inline array stored
// through one, and an inline switch over arrays with an unknown condition, read once and in loops.
template StaleNested() {
    signal input i;
    signal input c;
    signal input m[2][2][2];
    signal output plane[4];
    signal output corner;
    signal output cube[8];
    signal output pick[4];
    signal output first;
    var q[2][2];
    q = m[i];
    for (var k = 0; k < 4; k++) plane[k] <-- q[k \ 2][k % 2];
    corner <-- q[1][1];
    var box[2][2][2];
    box[i] = q;
    box[1 - i] = [[5, 6]];
    for (var k = 0; k < 8; k++) cube[k] <-- box[k \ 4][(k \ 2) % 2][k % 2];
    var p[2][2] = c == 0 ? [[1, 2], [3, 4]] : [[5, 6], [7, 8]];
    for (var k = 0; k < 4; k++) pick[k] <-- p[k \ 2][k % 2];
    first <-- p[1][0];
}

component main = StaleNested();
