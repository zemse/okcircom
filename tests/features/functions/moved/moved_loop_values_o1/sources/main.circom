pragma circom 2.2.3;

// Calls moved out of a template loop. A `while` body that is not a block runs its call once before the
// loop, so where constraint generation reads a new value each iteration the witness loop reads the moved one
// and runs another number of times (k is 3, 3, 5 where constraint generation computed 4, 3, 5). An `if` or
// inline switch whose condition changes between iterations stays in the reference's code, so its moved calls
// run every iteration, with the arguments it computed the one time constraint generation ran them; one whose
// condition computed one value every time does not, and a loop that never runs still runs its moved call.
function h(n) { log("h", n); return 2 * n + 1; }
function g(n) { return 2 * n + 1; }
function stepped(x) { log("stepped", x); var k = x; while (k < 3) k = k + g(k); return k; }

template MovedLoopValues() {
    signal input i;
    signal output o[8];
    var s = 0;
    var t = 0;
    for (var j = 0; j < 3; j++) {
        var k = 0;
        while (k < 3) k = k + g(k + j);
        log("k", k);
        o[j] <-- i * k;
        if (j != 1) s = s + h(j + 20);
        t = t + (j == 1 ? h(j + 30) : h(j + 40));
        if (j != 1) s = s + h(50);
        s = s + (j == 9 ? h(60) : h(61));
        if (j == 7) s = s + h(j + 70);
    }
    var q = 5;
    while (q < 3) q = q + h(q + 80);
    var m = 0;
    for (var j = 0; j < 2; j++) {
        var n = 0;
        while (n < 4) n = n + h(n + j);
        log("n", n);
        m = m + n;
    }
    o[3] <-- i + s;
    o[4] <-- i + t;
    o[5] <-- i * m;
    o[6] <-- stepped(0) * i;
    var r = stepped(0);
    o[7] <-- r * i;
}

component main = MovedLoopValues();
