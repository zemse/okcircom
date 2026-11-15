pragma circom 2.2.3;
pragma custom_templates;

// CG01 warnings print before a constraint generation error.
template custom G() {
    signal input a;
    signal input b;
    signal output o;
    signal t;
    t <-- a;
    o <-- t + b;
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    g.a <== a;
    o <== g.o;
}

component main = Main();
