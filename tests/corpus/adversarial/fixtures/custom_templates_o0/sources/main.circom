pragma circom 2.2.3;
pragma custom_templates;

template custom Gate() {
    signal input a;
    signal output o;
    o <-- a * a;
}

template T() {
    signal input a;
    signal output o;
    component g = Gate();
    g.a <== a;
    o <== g.o;
}

component main = T();
