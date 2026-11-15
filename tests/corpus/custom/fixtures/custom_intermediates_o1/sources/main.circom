pragma circom 2.2.3;
pragma custom_templates;

// CG01 warnings: intermediate signals and buses of a custom template, wherever declared.
bus Pair() {
    signal x;
    signal y;
}

template custom Gate(n) {
    signal input a;
    signal output o;
    Pair mid;
    signal t[n];
    for (var i = 0; i < n; i++) {
        t[i] <-- a + i;
    }
    if (n == 2) {
        signal u;
        u <-- t[0] * t[1];
    }
    mid.x <-- a;
    mid.y <-- 2 * a;
    signal w, v;
    w <-- mid.x;
    v <-- w + mid.y;
    o <-- t[1] * v;
}

template Main() {
    signal input a;
    signal output o;
    component g = Gate(2);
    g.a <== a;
    o <== g.o * a;
}

component main = Main();
