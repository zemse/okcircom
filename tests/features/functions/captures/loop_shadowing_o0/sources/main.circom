pragma circom 2.2.3;

// Shadowing: loop bodies and functions redeclare names of enclosing variables and parameters, and a
// for initializer reuses an outer variable.
function g(x) {
    var x2 = x;
    for (var y = 0; y < 2; y++) {
        var x = y;
        x2 += x;
    }
    return x2;
}

template LoopShadowing(n) {
    signal input a;
    signal output o[3];
    signal output p;
    var v = 5;
    for (var i = 0; i < 3; i++) {
        var v = i * 10;
        var n = v + 1;
        o[i] <== a * (v + g(i) + n);
    }
    var i;
    for (i = n; i > 0; i--) {
        v += i;
    }
    p <== a * (v + i);
}

component main = LoopShadowing(4);
