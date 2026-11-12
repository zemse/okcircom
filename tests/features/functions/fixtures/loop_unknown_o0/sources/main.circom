pragma circom 2.2.3;

// Loops with conditions unknown at compile time feed only the witness; a function returns from inside
// one, and a known call of the same function still folds to a constant.
function g(x, y) {
    var acc = 0;
    var i = 0;
    while (i < x) {
        if (i == y) {
            return acc;
        }
        acc += i * y;
        i++;
    }
    for (var k = 0; k < 4; k++) {
        if (acc > k) {
            acc -= k;
        } else {
            acc += 1;
        }
    }
    return acc;
}

template LoopUnknown() {
    signal input a;
    signal input b;
    signal output o;
    var r = 0;
    var s = 1;
    while (r < a) {
        r += 2;
        s = s * b;
    }
    o <-- (a > b ? g(a, b) : g(b, a)) + r + s;
    o * a === b;
    var known = g(5, 3);
    signal t;
    t <== a * known;
    if (b == 3) {
        r = g(a, 2);
    }
    signal u;
    u <-- r;
    u * t === o;
}

component main = LoopUnknown();
