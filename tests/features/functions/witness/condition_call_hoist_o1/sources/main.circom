pragma circom 2.2.3;
function z(x) { log("z", x); return x; }
function h(x) { log("h", x); return x + 5; }
function q(x) { log("q", x); return x * 3; }
template T() {
    signal input a;
    signal output o[5];
    if (z(a) > 2) o[0] <-- h(a) + 1; else o[0] <-- 1;
    if (z(a + 1) > 2) o[1] <-- h(a + 1) + 1; else o[1] <-- q(a) * 2;
    var t = 0;
    if (z(a + 2) > 2) t = h(a + 2) + 1; else t = q(a + 2);
    o[2] <-- t;
    if (z(3) > 2) o[3] <-- h(a + 3); else o[3] <-- 1;
    if (z(0) > 2) o[4] <-- h(a + 4); else o[4] <-- q(a + 4);
}
component main = T();
