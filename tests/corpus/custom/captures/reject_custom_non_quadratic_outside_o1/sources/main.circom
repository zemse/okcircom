pragma circom 2.2.3;
pragma custom_templates;

// Constraints over custom outputs still need to be quadratic.
template custom G() {
    signal input a;
    signal output o;
    o <-- a * a;
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    g.a <== a;
    o <== g.o * g.o * a;
}

component main = Main();
