pragma circom 2.0.5;
pragma custom_templates;

// CG05: custom templates need pragma circom 2.0.6 or later.
template custom G() {
    signal input a;
    signal output o;
    o <-- a;
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    g.a <== a;
    o <== g.o;
}

component main = Main();
