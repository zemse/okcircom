pragma circom 2.2.3;
pragma custom_templates;

// CG03 for components, anonymous ones included, and CG02 for the anonymous component's wiring.
template H() {
    signal input a;
    signal output o;
    o <== a;
}

template custom G() {
    signal input a;
    signal output o;
    component h = H();
    o <== H()(a);
    component c[2];
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    g.a <== a;
    o <== g.o;
}

component main = Main();
