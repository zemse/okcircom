pragma circom 2.2.3;
pragma custom_templates;

// BU01: extern_c on a template that is not custom, labelled between its name and body.
template extern_c E   {
    signal input a;
    signal output o;
    o <== a;
}

template Main() {
    signal input a;
    signal output o;
    component e = E();
    e.a <== a;
    o <== e.o;
}

component main = Main();
