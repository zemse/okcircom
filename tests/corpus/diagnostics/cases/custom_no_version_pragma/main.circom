pragma custom_templates;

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
