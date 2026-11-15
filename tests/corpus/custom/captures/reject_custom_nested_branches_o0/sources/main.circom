pragma circom 2.2.3;
pragma custom_templates;

// CG02 inside branches and loops, CG03 for a custom component in a custom template.
template custom Leaf() {
    signal input a;
    signal output o;
    o <-- a;
}

template custom G(n) {
    signal input a;
    signal output o;
    signal t[n];
    for (var i = 0; i < n; i++) {
        if (i == 0) {
            t[i] <== a;
        } else {
            t[i] <-- t[i - 1];
        }
    }
    while (n > 5) {
        o === a;
    }
    component l = Leaf();
    o <-- t[n - 1];
}

template Main() {
    signal input a;
    signal output o;
    component g = G(2);
    g.a <== a;
    o <== g.o;
}

component main = Main();
