pragma circom 2.2.3;

// `clean_sugar` moves a call that is not the whole expression of its statement into a variable assigned
// just before it. An `if` body that is not a block hands its moved calls to the `if`, so the witness runs
// them before the condition, whatever it gives; a block keeps them. A template's `if` decided at compile
// time keeps its calls in place.
function h(n) { log("h", n); return n + 1; }
function plusIf(x) { var s = 0; if (x == 5) s = s + h(x); return s; }
function bothArms(x) { var s = 0; if (x == 5) s = 2 + h(x + 10); else s = 3 + h(x + 20); return s; }
function nested(x) { var s = 0; if (x == 5) if (x == 6) s = 1 + h(x + 30); return s; }
function blockArm(x) { var s = 0; if (x == 5) { s = 2 + h(x + 40); } else s = 3 + h(x + 50); return s; }
function asserted(x) { if (x == 5) assert(h(x + 60) == 66); return x; }
function returned(x) { if (x == 5) return h(x + 70) + 1; return 0; }
function condition(x) { var s = 0; if (h(x + 80) == 2) s = h(x + 90) * 2; return s; }
function decided(x) { var s = 0; var c = 0; if (c == 1) s = h(100) + x; return s + x; }

template MovedIfBody() {
    signal input i;
    signal output o[11];
    o[0] <-- plusIf(i);
    o[1] <-- bothArms(i);
    o[2] <-- nested(i);
    o[3] <-- blockArm(i);
    o[4] <-- asserted(i);
    o[5] <-- returned(i);
    o[6] <-- condition(i);
    o[7] <-- decided(i);
    var s = 0;
    if (i == 5) s = 1 + h(i + 110);
    o[8] <-- s;
    var t = 0;
    if (1 == 0) t = 1 + h(120);
    o[9] <-- t + i;
    var u = 0;
    if (i == 5) { u = 1 + h(i + 130); }
    o[10] <-- u;
}

component main = MovedIfBody();
