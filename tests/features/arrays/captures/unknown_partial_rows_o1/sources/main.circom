pragma circom 2.2.3;

// Reads that leave dimensions through an index unknown at constraint generation: one unconstrained cell
// there, the whole selected row in the witness. Cells the folded store leaves known keep their value
// wherever every execution computed one.
function row(m, i) {
    return m[i];
}

function first(a) {
    return 7;
}

template PartialRows() {
    signal input i;
    signal input s[2][2];
    signal output o[14];
    var m[2][2] = [[1, 2], [3, 4]];
    var t[2][2] = [[7, 8], m[i]];
    o[0] <-- t[1][0];
    o[1] <-- t[1][1];
    var u[2][2] = [m[i], m[1 - i]];
    var k = 0;
    for (var a = 0; a < 2; a++) {
        for (var b = 0; b < 2; b++) {
            o[2 + 2 * a + b] <-- u[a][b] + k;
            k = k + i;
        }
    }
    var r[2] = row(m, i);
    o[6] <-- r[0];
    o[7] <-- r[1];
    var w[2][2];
    w[1] = s[i];
    o[8] <-- w[1][0];
    o[9] <-- w[1][1] + w[0][0];
    var x[2][2] = [[5, 6], s[1 - i]];
    o[10] <-- x[1][0] * x[0][1];
    o[11] <-- first(m[i]);
    var y[3][2];
    y[i + 1] = m[i];
    o[12] <-- y[1][0] + y[2][0];
    o[13] <-- y[1][1] + y[2][1];
    signal square <== i * i;
}

component main = PartialRows();
