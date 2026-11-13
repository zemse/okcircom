pragma circom 2.2.3;

// Template-level `if` on run-time conditions: variables and `<--` assignments in both branches.
template Choose() {
    signal input s;
    signal input x;
    signal output y;
    signal output z;
    signal output w;
    var t = 0;
    if (s > 10) {
        t = x * 2;
    } else {
        t = x + 100;
    }
    y <-- t;
    if (s == 0) {
        z <-- 1;
    } else {
        z <-- x \ s;
    }
    var u = 5;
    if (x != 9) {
        u = u + s;
        if (s < 3) {
            u = u * 2;
        }
    }
    w <-- u;
    log("t", t, "u", u);
}

component main = Choose();
