pragma circom 2.2.3;

// Parameterized buses whose lengths come from template parameters and a function, filled in loops.
function double(x) {
    return 2 * x;
}

bus Inner(k) {
    signal z[k];
    signal a;
}

bus Grid(r, c) {
    signal cells[r][c];
    Inner(c) rows[r];
    signal t[double(r)];
}

template Fill(r, c) {
    Grid(r, c) output g;
    signal input seed;
    for (var i = 0; i < r; i++) {
        for (var j = 0; j < c; j++) {
            g.cells[i][j] <== seed * (i + j + 1);
            g.rows[i].z[j] <== g.cells[i][j] + 1;
        }
        g.rows[i].a <-- seed + i;
        g.rows[i].a === seed + i;
    }
    for (var k = 0; k < 2 * r; k++) g.t[k] <== k * seed;
}

template BusParams(n) {
    signal input s;
    Grid(n, 2) output out;
    Grid(n, 2) mid;
    component f = Fill(n, 2);
    f.seed <== s;
    mid <== f.g;
    out.cells <== mid.cells;
    out.rows <== mid.rows;
    out.t[0] <== mid.t[3];
    out.t[1] <== mid.t[2];
    out.t[2] <== mid.t[1];
    out.t[3] <== mid.t[0] * mid.rows[1].a;
}

component main = BusParams(2);
