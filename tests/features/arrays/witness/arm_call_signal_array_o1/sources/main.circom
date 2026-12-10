pragma circom 2.1.0;

// Inline switches with an unknown condition whose arms are calls returning arrays, stored whole into signal
// arrays and rows: the witness stores the selected array.
function g(k) {
    var r[3];
    for (var j = 0; j < 3; j++) r[j] = k + j * 7;
    return r;
}

function h(k) {
    var r[2][3];
    r[0] = g(k);
    r[1] = g(k + 1);
    return r;
}

template M() {
    signal input a;
    signal output o[3];
    o <-- a > 1 ? g(1) : g(a);
    signal output p[2][3];
    p[1] <-- a > 2 ? g(a) : g(4);
    p[0] <-- a > 0 ? [a, 2, 3] : g(a + 1);
    signal output r[2][3];
    r <-- a > 1 ? h(1) : h(a);
    signal output s[4][3];
    for (var i = 0; i < 4; i++) s[i] <-- a > i ? g(i) : g(a * i);
}

component main = M();
