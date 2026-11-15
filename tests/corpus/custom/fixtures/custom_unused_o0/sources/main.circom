pragma circom 2.2.3;
pragma custom_templates;

// A custom template main never reaches is not checked, even with constraints in it.
template custom Bad() {
    signal input a;
    signal output o;
    o <== a * a;
}

template custom Good() {
    signal input a;
    signal output o;
    o <-- a + 1;
}

template Main() {
    signal input a;
    signal output o;
    component g = Good();
    g.a <== a;
    o <== g.o;
}

component main = Main();
