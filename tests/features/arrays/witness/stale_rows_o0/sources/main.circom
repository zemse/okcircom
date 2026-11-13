pragma circom 2.2.3;

// A row read through an unknown index leaves the cells after the first known (zero) at compile time while
// the witness holds the selected row. A read that always computes one value is that constant in the
// reference's witness; one in a loop reads the run-time value. Rows stored through an unknown index, a
// shorter inline array and a full one, take the copied run-time values.
template StaleRows() {
    signal input i;
    signal input m[2][3];
    signal output short[6];
    signal output full[6];
    signal output once[2];
    signal output loop[3];
    signal output sum[3];
    signal output copy[3];
    var r[3];
    r = m[i];
    var grid[2][3];
    grid[i] = r;
    grid[1 - i] = [7];
    for (var k = 0; k < 6; k++) short[k] <-- grid[k \ 3][k % 3];
    var wide[2][3];
    wide[i] = r;
    wide[1 - i] = [7, 8, 9];
    for (var k = 0; k < 6; k++) full[k] <-- wide[k \ 3][k % 3];
    once[0] <-- r[1];
    once[1] <-- r[2] * 2;
    for (var k = 0; k < 3; k++) loop[k] <-- r[k];
    for (var k = 0; k < 3; k++) sum[k] <-- r[k] + 1;
    var s[3];
    s = r;
    for (var k = 0; k < 3; k++) {
        var t = s[k];
        copy[k] <-- t;
    }
}

component main = StaleRows();
