pragma circom 2.2.3;

// `log` in calls whose value is known at compile time. The reference keeps a call whose own body ran a
// `log` (it is not simplified), so the witness prints it, unless an enclosing expression always computed
// one value and replaced the whole. A call folded for its value drops the logs of the calls it makes;
// a call run at run time prints them. A call in a loop condition runs once, before the loop.
function show(x) { log(x); return x; }
function tagged(x) { log("tagged", x, "end"); return x + 1; }
function quiet(x) { return show(x) + 1; }
function relay(x) { var y = show(x); return y; }
function runtime(x) { log("runtime", x); return x + show(12); }
function stale(m, i) { var r[2] = [5, 6]; r = m[i]; log("stale", r[1]); return 7; }

template FoldedCallLogs() {
    signal input i;
    signal output o[20];
    var m[3] = [10, 20, 30];
    var p[2][2] = [[1, 2], [3, 4]];
    o[0] <-- show(3) + i;
    o[1] <-- show(4);
    o[2] <-- show(5) * 2;
    for (var k = 0; k < 3; k++) { o[3 + k] <-- show(7) + i; }
    for (var k = 0; k < 2; k++) { o[6 + k] <-- show(k); }
    o[8] <-- tagged(2);
    o[9] <-- quiet(6);
    var v = show(8);
    o[10] <-- v;
    o[11] <-- relay(i);
    o[12] <-- runtime(i);
    o[13] <-- runtime(5);
    o[14] <-- show(3) + show(4);
    o[15] <-- (i == 1 ? show(5) : 6) + i;
    o[16] <-- m[show(2)] + i;
    var s = 0;
    for (var k = 0; k < show(3); k++) { s += k; }
    o[17] <-- s + i;
    o[18] <-- -show(9) + show(10) * i;
    if (show(11) == 11) { o[19] <-- stale(p, i); } else { o[19] <-- 0; }
}

component main = FoldedCallLogs();
