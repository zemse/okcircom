pragma circom 2.2.3;

// A `while` body that is not a block hands its moved calls to the loop: the witness runs them once, before
// the loop, and every iteration reads that value (`stepped` adds h(x - 1) each time). Constraint generation
// still calls them each iteration.
function h(n) { log("h", n); return n + 1; }
function stepped(x) { var k = x - 1; while (k < 5) k = k + h(k); return k; }
function counted(x) { var k = 0; while (k < 3) k = k + h(1); return k + x; }
function twice(x) { var k = 0; while (k < 2) k = k + h(x + 10) - h(x + 20) + 11; return k; }
function blockBody(x) { var k = 0; while (k < 2) { k = k + h(x + 30) - x - 30; } return k; }

template MovedWhileBody() {
    signal input i;
    signal output o[6];
    o[0] <-- stepped(i);
    o[1] <-- counted(i);
    o[2] <-- twice(i);
    o[3] <-- blockBody(i);
    var k = 0;
    while (k < 3) k = k + h(k + 40) - 40;
    o[4] <-- k + i;
    var j = 0;
    while (j < i) j = j + h(j + 50) - j - 50;
    o[5] <-- j;
}

component main = MovedWhileBody();
