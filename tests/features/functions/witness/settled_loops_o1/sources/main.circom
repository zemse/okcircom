pragma circom 2.2.3;
function endless(x) { var i = 0; var s = 0; while (1) { if (i * i > x) { log("endless", i, s); return i; } s += i; i++; } return 0; }
function stepped(x) { var s = 0; for (var i = 0; i < 1000000; i += 1) { if (i > x) { return s + i; } s += i * 2; } return 0; }
function nested(x) { var t = 0; for (var j = 0; j < 3; j++) { var i = 0; while (1) { if (i > x + j) { t += i; i = 2000000; } else { i++; } if (i == 2000000) { return t * 10 + j; } } } return t; }
template T() {
    signal input a;
    signal output o[3];
    o[0] <-- endless(a);
    o[1] <-- stepped(a);
    o[2] <-- nested(a);
}
component main = T();
