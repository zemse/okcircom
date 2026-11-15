pragma circom 2.2.3;
pragma custom_templates;

// CG02 for `_ <==`.
template custom G() {
    signal input a;
    signal output o;
    _ <== a * 2;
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
