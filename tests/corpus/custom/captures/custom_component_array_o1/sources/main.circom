pragma circom 2.2.3;
pragma custom_templates;

// An array of custom components created in a loop, each its own specialization.
template custom Step(i) {
    signal input in;
    signal output out;
    out <-- in * in + i;
}

template Main(n) {
    signal input a;
    signal output o;
    component s[n];
    for (var i = 0; i < n; i++) {
        s[i] = Step(i % 2);
        s[i].in <== i == 0 ? a : s[i - 1].out;
    }
    o <== s[n - 1].out;
}

component main = Main(4);
