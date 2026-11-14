pragma circom 2.2.3;

// Reads of cells a folded store leaves stale, made in a loop before that store: a read that computed
// different values across iterations reads the run-time cell in all of them. A template argument takes the
// value constraint generation computed.
template Times(n) {
    signal input x;
    signal output y;
    y <== x * n;
}

template StaleLoopReads() {
    signal input i;
    signal output o[4];
    signal output p;
    var m[2][2] = [[1, 2], [3, 4]];
    var r[2] = [5, 6];
    for (var k = 0; k < 2; k++) {
        o[k] <-- r[1];
        r = m[i];
        r[1] = r[1] + 1;
    }
    var s[2] = [5, 6];
    for (var k = 0; k < 2; k++) {
        o[2 + k] <-- s[1] * 2;
        s = m[1 - i];
    }
    component c = Times(r[1]);
    c.x <== i;
    p <== c.y;
}

component main = StaleLoopReads();
